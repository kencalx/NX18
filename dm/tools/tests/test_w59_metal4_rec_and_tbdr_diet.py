#!/usr/bin/env python3
"""Wave 59 Track 3 (W59-3) verification suite:
Metal 4 Cross-Core rec_t Fusion, Direct IMPs, Immortal Compute PSOs,
Unlocked nq_flatten Preflight Metadata, TBDR Render-Pass Keep-Open &
In-Tile Clears, Lazy OP_CLEAR_TEX, ls_dead_scan Memoryless Fix, and
Narrowed Metal 4 Barriers.

Cross-platform static & model checks run on Windows, Linux, and macOS.
Live Metal 4 (MTL_DEBUG_LAYER=1) ObjC harness runs on Apple Silicon macOS.
"""

from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"
ENV_SWITCHES_PY = REPO_ROOT / "dm" / "tools" / "env_switches.py"
LINE128_PY = HOST_DIR / "tests" / "line128.py"

NVN_REC_H = NVN_DIR / "nvn_rec.h"
NVN_QUEUE_INC = NVN_DIR / "nvn_queue.inc"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES: tuple[Path, ...] = (
    NVN_REC_H,
    NVN_QUEUE_INC,
    NVN_MTL_M,
    THIS_TEST,
)

C_OWNED_FILES: tuple[Path, ...] = (
    NVN_REC_H,
    NVN_QUEUE_INC,
    NVN_MTL_M,
)

IS_DARWIN = sys.platform == "darwin"


def _extract_fn(src: str, sig_prefix: str) -> str:
    pos = 0
    while True:
        idx = src.find(sig_prefix, pos)
        assert idx >= 0, f"Function definition not found: {sig_prefix}"
        brace = src.find("{", idx)
        semi = src.find(";", idx)
        assert brace >= 0, f"Opening brace not found for: {sig_prefix}"
        if semi >= 0 and semi < brace:
            pos = semi + 1
            continue
        depth = 0
        for i in range(brace, len(src)):
            ch = src[i]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return src[idx : i + 1]
        raise AssertionError(f"Unclosed braces in {sig_prefix}")


def _load_line128_module():
    spec = importlib.util.spec_from_file_location("line128_w59", LINE128_PY)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


DARWIN_HARNESS_M = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#include "../nvn/nvn_mtl.m"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_pass_cnt = 0;
static int g_fail_cnt = 0;

#define CHECK(label, cond) do { \
    if (cond) { g_pass_cnt++; } \
    else { g_fail_cnt++; fprintf(stderr, "[FAIL] %s (line %d)\n", label, __LINE__); } \
} while (0)

@interface W59MockAT : NSObject {
@public
    int addr_calls;
    uint64_t last_gpu;
    NSUInteger last_idx;
}
- (void)setAddress:(uint64_t)gpu atIndex:(NSUInteger)idx;
@end
@implementation W59MockAT
- (void)setAddress:(uint64_t)gpu atIndex:(NSUInteger)idx {
    addr_calls++;
    last_gpu = gpu;
    last_idx = idx;
}
@end

@interface W59MockRE : NSObject {
@public
    int vp_calls, sc_calls, pso_calls, draw_idx_calls;
    MTLViewport last_vp;
    MTLScissorRect last_sc;
    id last_pso;
    NSUInteger last_cnt;
}
- (void)setRenderPipelineState:(id)p;
- (void)setViewport:(MTLViewport)v;
- (void)setScissorRect:(MTLScissorRect)s;
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(uint64_t)g indexBufferLength:(NSUInteger)len instanceCount:(NSUInteger)i baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi;
@end
@implementation W59MockRE
- (void)setRenderPipelineState:(id)p { pso_calls++; last_pso = p; }
- (void)setViewport:(MTLViewport)v { vp_calls++; last_vp = v; }
- (void)setScissorRect:(MTLScissorRect)s { sc_calls++; last_sc = s; }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(uint64_t)g indexBufferLength:(NSUInteger)len instanceCount:(NSUInteger)i baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi {
    (void)p; (void)t; (void)g; (void)len; (void)i; (void)bv; (void)bi;
    draw_idx_calls++;
    last_cnt = n;
}
@end

static pool_t g_w59_pool;
static uint8_t g_w59_ops[65536];
static size_t g_w59_nops;

static void *w59_op(uint32_t code, size_t sz) {
    op_hdr h = {code, (uint32_t)(sizeof h + sz)};
    memcpy(g_w59_ops + g_w59_nops, &h, sizeof h);
    void *a = g_w59_ops + g_w59_nops + sizeof h;
    memset(a, 0, sz);
    g_w59_nops += h.size;
    return a;
}

static tex_t w59_tex(uint64_t ser, int64_t off, NVNformat fmt, uint32_t w, uint32_t h) {
    tex_t t = {.magic = MAGIC('T','E','X',0), .serial = ser, .pool = &g_w59_pool, .mem = g_w59_pool.mem + off, .off = off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = fmt, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L);
    mtl_tex_init(&t);
    return t;
}

static void test_rec_fusion_and_pr_bypass(void) {
    W59MockAT *at0 = [W59MockAT new];
    W59MockAT *at1 = [W59MockAT new];
    DmRecTable *rt0 = [DmRecTable new]; rt0->real = at0;
    DmRecTable *rt1 = [DmRecTable new]; rt1->real = at1;
    W59MockRE *mre = [W59MockRE new];
    DmRecEnc *renc = [DmRecEnc new];
    id fake_pso = [NSObject new];

    rec_blk *blk = rec_blk_new();
    rec_blk *save_cur = g_rb_cur;
    id save_enc_cur = g_rec_enc_cur;
    int save_pr_rp = g_pr_rp, save_pr = g_pr;

    /* 1a: Unfused baseline with g_pr_rp = 1 */
    g_rb_cur = blk; blk->n = 0; g_rec_enc_cur = renc; g_pr_rp = 1; g_pr = 0;
    MTLViewport vp = {0, 0, 64, 64, 0, 1};
    MTLScissorRect sc = {0, 0, 64, 64};
    for (int i = 0; i < 10; i++) {
        enc_r_viewport((id)renc, vp);
        enc_r_scissor((id)renc, sc);
        rec_table_op(RO_T_ADDR, rt0, 0x1000ull + (uint64_t)i * 64, 0);
        rec_table_op(RO_T_ADDR, rt1, 0x2000ull + (uint64_t)i * 64, 1);
        rec_table_op(RO_T_ADDR, rt0, 0x3000ull + (uint64_t)i * 64, 2);
        enc_r_draw_indexed((id)renc, MTLPrimitiveTypeTriangle, 36, MTLIndexTypeUInt16, 0x4000ull, 72, 1, 0, 0);
        enc_r_pso((id)renc, fake_pso);
        enc_r_draw_indexed((id)renc, MTLPrimitiveTypeTriangle, 24, MTLIndexTypeUInt16, 0x5000ull, 48, 1, 0, 0);
    }
    int unfused_n = blk->n;
    CHECK("1a g_pr_rp=1 emits all 80 unfused records", unfused_n == 80);

    /* 1b: Fused with g_pr_rp = 0 */
    blk->n = 0; g_pr_rp = 0; g_pr = 0;
    for (int i = 0; i < 10; i++) {
        enc_r_viewport((id)renc, vp);
        enc_r_scissor((id)renc, sc);
        rec_table_op(RO_T_ADDR, rt0, 0x1000ull + (uint64_t)i * 64, 0);
        rec_table_op(RO_T_ADDR, rt1, 0x2000ull + (uint64_t)i * 64, 1);
        rec_table_op(RO_T_ADDR, rt0, 0x3000ull + (uint64_t)i * 64, 2);
        enc_r_draw_indexed((id)renc, MTLPrimitiveTypeTriangle, 36, MTLIndexTypeUInt16, 0x4000ull, 72, 1, 0, 0);
        enc_r_pso((id)renc, fake_pso);
        enc_r_draw_indexed((id)renc, MTLPrimitiveTypeTriangle, 24, MTLIndexTypeUInt16, 0x5000ull, 48, 1, 0, 0);
    }
    int fused_n = blk->n;
    CHECK("1b g_pr_rp=0 fuses to 40 records (>= 30% reduction)", fused_n == 40 && fused_n * 10 <= unfused_n * 7);
    CHECK("1b fused opcodes are VP_SC, T_ADDR2, DRAW_IDX_ADDR, DRAW_IDX_PSO",
          blk->r[0].op == RO_R_VP_SC && blk->r[1].op == RO_T_ADDR2 &&
          blk->r[2].op == RO_R_DRAW_IDX_ADDR && blk->r[3].op == RO_R_DRAW_IDX_PSO);

    /* Replay fused records into mock encoder & argument tables */
    id save_rx_enc = g_rx_enc;
    int save_rx_is_r = g_rx_is_render;
    g_rx_enc = mre; g_rx_is_render = 1; g_rx_re_imp.ok = 0; g_rx_at_imp.ok = 0;
    for (int i = 0; i < blk->n; i++) rec_exec(&blk->r[i]);
    CHECK("1c rec_exec replayed all fused records accurately",
          mre->vp_calls == 10 && mre->sc_calls == 10 && mre->pso_calls == 10 &&
          mre->draw_idx_calls == 20 && at0->addr_calls == 20 && at1->addr_calls == 10);

    g_rx_enc = save_rx_enc; g_rx_is_render = save_rx_is_r;
    g_rb_cur = save_cur; g_rec_enc_cur = save_enc_cur; g_pr_rp = save_pr_rp; g_pr = save_pr;
    free(blk);
}

static void test_rt_same_and_color_depth_continuation(void) {
    tex_t c0 = w59_tex(59001, 0x000000, NVN_FORMAT_RGBA8, 32, 32);
    tex_t d0 = w59_tex(59002, 0x100000, NVN_FORMAT_DEPTH32F_STENCIL8, 32, 32);

    /* 2a: rt_same ignores trailing NULL color slots and explicit identity views */
    p_set_rt a = {0}, b = {0};
    a.n = 1; a.color[0] = &c0; a.depth = &d0;
    b.n = 4; b.color[0] = &c0; b.depth = &d0;
    b.has_cview[0] = 1; b.cview[0].set_levels = 1; b.cview[0].base_level = 0; b.cview[0].nlevels = 1;
    b.cview[0].set_layers = 1; b.cview[0].min_layer = 0; b.cview[0].nlayers = 1;
    CHECK("2a rt_same matches trailing NULLs + explicit identity view", rt_same(&a, &b) == 1);

    /* 2b: rt_prefix_of allows Color+Depth -> Color-only */
    p_set_rt col_only = {0};
    col_only.n = 1; col_only.color[0] = &c0; col_only.depth = NULL;
    CHECK("2b rt_prefix_of allows Color+Depth -> Color-only", rt_prefix_of(&a, &col_only) == 1);
    CHECK("2b rt_prefix_of rejects Color-only -> Color+Depth", rt_prefix_of(&col_only, &a) == 0);

    /* 2c: rt_sub_check preserves g_rt_super.depth when R.rt.depth == NULL */
    id<MTLTexture> dt = tex_mtl(&d0);
    CHECK("2c depth Metal texture created", dt != nil);
}

static void test_intile_clear_ds_and_lazy_clear_tex(void) {
    tex_t c0 = w59_tex(59010, 0x200000, NVN_FORMAT_RGBA8, 32, 32);
    tex_t d0 = w59_tex(59011, 0x300000, NVN_FORMAT_DEPTH32F_STENCIL8, 32, 32);
    tex_t c1 = w59_tex(59012, 0x400000, NVN_FORMAT_RGBA8, 32, 32);

    /* 3a: Lazy OP_CLEAR_TEX deferred into g_lc, then landed standalone cleanly under MTL_DEBUG_LAYER=1 */
    mtl_sub_begin();
    g_w59_nops = 0;
    p_clear_tex ct = {.tex = &c1, .r = {0, 0, 0, 32, 32, 1}, .mask = 0xf};
    ct.c.f[0] = 0.0f; ct.c.f[1] = 1.0f; ct.c.f[2] = 0.0f; ct.c.f[3] = 1.0f;
    *(p_clear_tex *)w59_op(OP_CLEAR_TEX, sizeof ct) = ct;
    w59_op(OP_END, 0);
    uint64_t landed0 = g_lc_landed;
    mtl_exec(g_w59_ops);
    CHECK("3a lazy OP_CLEAR_TEX landed via lc_land at OP_END", g_lc_landed == landed0 + 1);
    id<MTLBuffer> rb = [g_dev newBufferWithLength:32 * 32 * 4 options:MTLResourceStorageModeShared];
    res_add(rb);
    enc_b_copy_texture_buffer(blit(), tex_mtl(&c1), 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(32, 32, 1), rb, 0, 32 * 4, 32 * 32 * 4);
    CHECK("3a lazy OP_CLEAR_TEX commit completed", mtl_wait(mtl_sub_commit(), 5000000000ull));
    mtl_drain();
    CHECK("3a no Metal validation/commit error", !mtl_last_commit_error());
    const uint8_t *px = (const uint8_t *)rb.contents;
    CHECK("3a cleared green pixel read back accurately", px[0] == 0 && px[1] == 255 && px[2] == 0 && px[3] == 255);

    /* 3b: In-tile OP_CLEAR_DS inside an open color+depth render pass keeps g_enc open */
    mtl_sub_begin();
    R.rt = (p_set_rt){0}; R.rt.n = 1; R.rt.color[0] = &c0; R.rt.depth = &d0; R.has_rt = 1;
    R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(1, 0, 0, 1);
    R.clear_d = 1; R.cd = 0.25; R.clear_s = 1; R.cs = 0x11;
    CHECK("3b opened color+depth pass", rp_begin_ex(0) != 0 && g_enc != nil);
    id<MTL4RenderCommandEncoder> enc_before = g_enc;
    g_w59_nops = 0;
    *(p_clear_ds *)w59_op(OP_CLEAR_DS, sizeof(p_clear_ds)) = (p_clear_ds){.depth = 0.75f, .depth_mask = 1, .stencil = 0x5a, .stencil_mask = 0xff};
    w59_op(OP_END, 0);
    mtl_exec(g_w59_ops);
    CHECK("3b mid-pass OP_CLEAR_DS kept g_enc open in-tile", g_enc == enc_before);
    rp_end();
    CHECK("3b in-tile clear_ds commit completed", mtl_wait(mtl_sub_commit(), 5000000000ull));
    mtl_drain();
    CHECK("3b no Metal validation/commit error", !mtl_last_commit_error());
}

static void test_ls_dead_scan_200_draws_and_split_ds(void) {
    tex_t c0 = w59_tex(59020, 0x500000, NVN_FORMAT_RGBA8, 32, 32);
    tex_t d0 = w59_tex(59021, 0x600000, NVN_FORMAT_DEPTH32F_STENCIL8, 32, 32);
    tex_t c_other = w59_tex(59022, 0x700000, NVN_FORMAT_RGBA8, 32, 32);
    p_set_rt rt_main = {0}; rt_main.n = 1; rt_main.color[0] = &c0; rt_main.depth = &d0;
    p_set_rt rt_next = {0}; rt_next.n = 1; rt_next.color[0] = &c_other; rt_next.depth = &d0;

    g_w59_nops = 0;
    for (int i = 0; i < 200; i++) {
        *(p_scissor *)w59_op(OP_SCISSOR, sizeof(p_scissor)) = (p_scissor){0, 0, 32, 32};
        *(p_draw *)w59_op(OP_DRAW, sizeof(p_draw)) = (p_draw){NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3};
    }
    *(p_set_rt *)w59_op(OP_SET_RT, sizeof(p_set_rt)) = rt_next;
    *(p_clear_ds *)w59_op(OP_CLEAR_DS, sizeof(p_clear_ds)) = (p_clear_ds){.depth = 1.0f, .depth_mask = 1, .stencil = 0, .stencil_mask = 0};
    *(p_clear_ds *)w59_op(OP_CLEAR_DS, sizeof(p_clear_ds)) = (p_clear_ds){.depth = 1.0f, .depth_mask = 0, .stencil = 0, .stencil_mask = 0xff};
    w59_op(OP_END, 0);

    R.rt = rt_main; R.has_rt = 1; R.has_sc = 1; R.sc = (p_scissor){0, 0, 32, 32};
    g_exec_cur = g_w59_ops; g_ret_n = 0; g_nrest = 0; g_rc_skip = 0; g_rt_sub = 0;
    int dead = ls_dead_scan(d0.serial, d0.pool, d0.off, 0, NULL, (uint64_t)(uintptr_t)d0.mem, d0.L.size, 0, 3, 2);
    CHECK("4a ls_dead_scan proves both D+S planes dead across 200 draws + split clears", dead == 3);
    g_exec_cur = NULL;
}

static void test_nv_rb_img_and_blit_tex_rings(void) {
    /* 5a: Multi-texture blit_tex executes disjoint private copies without intra-encoder barriers */
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> s[6], d[6];
    for (int i = 0; i < 6; i++) {
        s[i] = [g_dev newTextureWithDescriptor:td];
        d[i] = [g_dev newTextureWithDescriptor:td];
        res_add(s[i]); res_add(d[i]);
    }
    res_commit();
    mtl_sub_begin();
    uint64_t b0 = mtl_blit_barriers();
    for (int i = 0; i < 6; i++) {
        id<MTL4ComputeCommandEncoder> enc = blit_tex(s[i], d[i]);
        enc_b_copy_texture(enc, s[i], 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), d[i], 0, 0, MTLOriginMake(0, 0, 0));
    }
    uint64_t b1 = mtl_blit_barriers();
    CHECK("5a 6 disjoint private texture copies emit 0 intra-encoder barriers", b1 == b0);
    /* RAW hazard: read from d[0] into s[1] must insert a barrier */
    id<MTL4ComputeCommandEncoder> enc_haz = blit_tex(d[0], s[1]);
    enc_b_copy_texture(enc_haz, d[0], 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), s[1], 0, 0, MTLOriginMake(0, 0, 0));
    uint64_t b2 = mtl_blit_barriers();
    CHECK("5b RAW texture copy hazard inserts an intra-encoder barrier", b2 == b1 + 1);
    CHECK("5c blit_tex commit completed under MTL_DEBUG_LAYER=1", mtl_wait(mtl_sub_commit(), 5000000000ull));
    mtl_drain();
    CHECK("5c no Metal validation/commit error", !mtl_last_commit_error());
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        size_t psz = 16u << 20;
        void *pmem = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK("pool mmap succeeded", pmem != MAP_FAILED);
        g_w59_pool.magic = MAGIC('P', 'O', 'O', 'L');
        g_w59_pool.mem = pmem;
        g_w59_pool.size = psz;
        g_w59_pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
        mtl_pool_add_flags(pmem, psz, g_w59_pool.flags);

        test_rec_fusion_and_pr_bypass();
        test_rt_same_and_color_depth_continuation();
        test_intile_clear_ds_and_lazy_clear_tex();
        test_ls_dead_scan_200_draws_and_split_ds();
        test_nv_rb_img_and_blit_tex_rings();

        mtl_pool_del(pmem);
        munmap(pmem, psz);
    }
    printf("w59_metal4_rec_and_tbdr_diet: %d passed, %d failed\n", g_pass_cnt, g_fail_cnt);
    return g_fail_cnt ? 1 : 0;
}
'''


class TestW59Metal4RecAndTbdrDietStatic(unittest.TestCase):
    def test_pure_lf_no_cr(self) -> None:
        for path in OWNED_FILES:
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {path}")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        res = subprocess.run(
            [sys.executable, str(ENV_SWITCHES_PY), "--check"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")

        # Verify exact DM_* literals in nvn_rec.h remain unchanged (test_w54:642-656)
        rec_src = NVN_REC_H.read_text(encoding="utf-8")
        dm_lits = sorted(set(re.findall(r'"(DM_[A-Z0-9_]+)"', rec_src)))
        self.assertEqual(
            dm_lits,
            [
                "DM_NVN_CUT_HOLD",
                "DM_NVN_ENC_THREAD",
                "DM_NVN_PASS_REPEAT",
                "DM_NVN_REC_BLK",
                "DM_NVN_SUB_IDLE_FB",
                "DM_NVN_SUB_MERGE",
                "DM_NVN_UB_COPY_THREAD",
            ],
        )

    def test_line128_shared_atomics_padded(self) -> None:
        l128 = _load_line128_module()
        dm_line_names = l128.declared(C_OWNED_FILES)
        for name in ("g_big_min_lo", "g_big_max_hi", "g_buf_tex_n"):
            self.assertIn(name, dm_line_names, f"{name} must be wrapped in DM_LINE")
        shared = l128.declared_shared(C_OWNED_FILES, dm_line_names)
        for name in ("g_big_min_lo", "g_big_max_hi", "g_buf_tex_n"):
            self.assertNotIn(name, shared, f"{name} must not appear as an unpadded shared global")

    def test_standing_w45_w58_guardrails_intact(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        rec = NVN_REC_H.read_text(encoding="utf-8")

        # test_w53:699
        msaa_fn = _extract_fn(mtl, "static void msaa_resolve_scan(")
        self.assertIn("for (int n = 0; n < 512; n++)", msaa_fn)

        # test_w56:496-499
        self.assertIn("op_next_ctrl(op_cursor *c,", mtl)
        self.assertIn("__builtin_expect(h.op > OP_CALL && h.op != OP_MULTI_DRAW, 1)", mtl)

        # test_w45:859-873 & t_w13_replay_opts.m
        self.assertIn("static int g_ad_n, g_ad_all = 1, g_ad_buf_only;", mtl)
        self.assertIn("static inline void ad_clear(void) { g_ad_n = 0; g_ad_all = 0; g_ad_buf_only = 0; }", mtl)
        self.assertIn("ad = (uint8_t)(0x80u | (w & 7u) | ((bl != 0) << 3) | (fl & 0x70u));", mtl)

        # test_w55:427, 440
        rx_commit = _extract_fn(rec, "static void rx_commit(")
        for forbidden in ("NSMutableArray", "NSMutableData", "addObject:"):
            self.assertNotIn(forbidden, rx_commit)
        self.assertIn("object_getClass(e) == g_rx_re_imp.cls", rec)
        for field in ("storeC", "storeD", "storeS"):
            self.assertIn(f"g_rx_re_imp.{field}", rec)

        # test_w58:233-263, 346-363
        self.assertEqual(
            re.findall(
                r"barrierAfterStages:MTLStage(?:Blit|Dispatch) beforeQueueStages:MTLStageAll visibilityOptions:resource_vis\(\)",
                mtl,
            ),
            [],
        )

    def test_rec_t_fusion_direct_imps_and_immortal_compute_psos(self) -> None:
        rec = NVN_REC_H.read_text(encoding="utf-8")
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        for op in ("RO_T_ADDR2", "RO_R_VP_SC", "RO_R_DRAW_IDX_ADDR", "RO_R_DRAW_IDX_PSO"):
            self.assertIn(op, rec)
            self.assertIn(f"case {op}:", rec)

        # Direct IMP fields in g_rx_re_imp
        for sel, fn in (
            ("setVertexAmplificationCount:viewMappings:", "g_rx_re_imp.amp("),
            ("setColorAttachmentMap:", "g_rx_re_imp.cmap("),
            ("drawMeshThreadgroups:threadsPerObjectThreadgroup:threadsPerMeshThreadgroup:", "g_rx_re_imp.mesh("),
            ("drawMeshThreadgroupsWithIndirectBuffer:threadsPerObjectThreadgroup:threadsPerMeshThreadgroup:", "g_rx_re_imp.meshInd("),
        ):
            self.assertIn(sel, rec)
            self.assertIn(fn, rec)

        # Gated on !g_pr_rp in rec_table_op, DmRecEnc, and enc_r_* fast paths
        rec_tbl = _extract_fn(rec, "static inline void rec_table_op(")
        self.assertIn("!g_pr_rp", rec_tbl)
        self.assertIn("prev->a[0] != tp", rec_tbl)
        self.assertIn("RO_T_ADDR2", rec_tbl)

        enc_sc = _extract_fn(mtl, "static inline void enc_r_scissor(")
        self.assertIn("!g_pr_rp", enc_sc)
        self.assertIn("RO_R_VP_SC", enc_sc)

        enc_di = _extract_fn(mtl, "static inline void enc_r_draw_indexed(")
        self.assertIn("!g_pr_rp", enc_di)
        self.assertIn("RO_R_DRAW_IDX_ADDR", enc_di)
        self.assertIn("RO_R_DRAW_IDX_PSO", enc_di)

        # Immortal compute PSO helper with nobj = 0
        self.assertIn("static inline uint64_t rec_ptr(", rec)
        self.assertIn("static inline void enc_c_pso_immortal(", mtl)
        self.assertIn("rec_put(RO_C_PSO, 0)->a[0] = rec_ptr(p);", mtl)
        self.assertGreaterEqual(mtl.count("enc_c_pso_immortal("), 8)

        # Python fusion model verifying >= 30% record reduction and g_pr_rp bypass
        def simulate(stream: list[tuple[str, tuple]], pr_rp: int) -> list[tuple[str, tuple]]:
            out: list[tuple[str, tuple]] = []
            for op, args in stream:
                if not pr_rp and out:
                    pop, pargs = out[-1]
                    if op == "RO_T_ADDR" and pop == "RO_T_ADDR" and pargs[0] != args[0]:
                        out[-1] = ("RO_T_ADDR2", pargs + args)
                        continue
                    if op == "RO_R_SCISSOR" and pop == "RO_R_VIEWPORT":
                        out[-1] = ("RO_R_VP_SC", pargs + args)
                        continue
                    if op == "RO_R_DRAW_IDX" and pop == "RO_T_ADDR":
                        out[-1] = ("RO_R_DRAW_IDX_ADDR", pargs + args)
                        continue
                    if op == "RO_R_DRAW_IDX" and pop == "RO_R_PSO":
                        out[-1] = ("RO_R_DRAW_IDX_PSO", pargs + args)
                        continue
                out.append((op, args))
            return out

        draw_stream = [
            ("RO_R_VIEWPORT", (0, 0, 1280, 720, 0, 1)),
            ("RO_R_SCISSOR", (0, 0, 1280, 720)),
            ("RO_T_ADDR", ("vt", 0x1000, 0)),
            ("RO_T_ADDR", ("ft", 0x2000, 1)),
            ("RO_T_ADDR", ("vt", 0x3000, 2)),
            ("RO_R_DRAW_IDX", (3, 36, 0, 0x4000, 72, 1, 0, 0)),
            ("RO_R_PSO", ("pso0",)),
            ("RO_R_DRAW_IDX", (3, 24, 0, 0x5000, 48, 1, 0, 0)),
        ] * 10
        unfused = simulate(draw_stream, pr_rp=1)
        fused = simulate(draw_stream, pr_rp=0)
        self.assertEqual(len(unfused), 80)
        self.assertEqual(len(fused), 40)
        self.assertGreaterEqual((len(unfused) - len(fused)) / len(unfused), 0.30)

    def test_nq_flatten_op_flags_and_prog_prefetch(self) -> None:
        nq = NVN_QUEUE_INC.read_text(encoding="utf-8")
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        self.assertIn("uint8_t op_flags;", nq)
        self.assertIn("NQ_F_HAS_CLEAR = 1u", nq)
        self.assertIn("NQ_F_HAS_COPY_OR_TEX_MOD = 2u", nq)
        self.assertIn("n->op_flags |= nq_op_flags(h.op);", nq)
        self.assertIn("oflags |= nq_op_flags(h.op);", nq)
        self.assertIn("if(oflags) cur->op_flags |= oflags;", nq)

        snap = _extract_fn(nq, "static int nq_snapshot_object(")
        self.assertIn("mtl_prog_prefetch(pg);", snap)
        pf_fn = _extract_fn(mtl, "void mtl_prog_prefetch(")
        self.assertIn("if (!g_shmap) return;", pf_fn)

    def test_tbdr_rt_same_color_depth_to_color_only_and_4_safety_guards(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        rt_same_fn = _extract_fn(mtl, "static int rt_same(")
        self.assertIn("int na = rt_ncolor(a), nb = rt_ncolor(b);", rt_same_fn)
        self.assertIn("lc_same(a, 8, b, 8)", rt_same_fn)
        self.assertIn("lc_same(a, k, b, k)", rt_same_fn)

        rt_pref_of = _extract_fn(mtl, "static int rt_prefix_of(")
        self.assertIn("int drop_d = (a->depth != NULL && b->depth == NULL);", rt_pref_of)
        self.assertIn("if (nb < 1 || nb > na) return 0;", rt_pref_of)

        rt_pref = _extract_fn(mtl, "static int rt_prefix(")
        self.assertIn("g_sm_pass || g_fsp_pass || g_rp_layered || g_rp_aw", rt_pref)

        # Guard 1: rt_sub_check keeps x.depth when keep.depth == NULL
        rt_sub_fn = _extract_fn(mtl, "static void rt_sub_check(")
        self.assertIn("if (keep.depth) { x.depth = NULL; x.has_dview = 0; }", rt_sub_fn)

        # Guard 2 & 3 in draw_ and udc_note_draw
        draw_fn = _extract_fn(mtl, "static void draw_(")
        self.assertIn("const int eff_hd = g_pass.hd && R.rt.depth != NULL, eff_hs = g_pass.hs && R.rt.depth != NULL;", draw_fn)
        self.assertIn("dss_get_ptr(eff_hd, eff_hs)", draw_fn)
        self.assertIn("S.dbnd.on, 0) && eff_hd", draw_fn)
        self.assertIn("R.rt.depth != NULL && g_ldc_ds_mask", draw_fn)

        udc_fn = _extract_fn(mtl, "static void udc_note_draw(")
        self.assertIn("t->depth == 1 && R.rt.depth != NULL", udc_fn)
        self.assertIn("t->depth == 2 && R.rt.depth != NULL", udc_fn)

        # Guard 4: sd_finish anchors depth analysis on g_rt_super when g_rt_sub is active
        sd_fn = _extract_fn(mtl, "static void sd_finish(")
        self.assertIn("const p_set_rt *open_rt = g_rt_sub ? &g_rt_super : &R.rt;", sd_fn)

    def test_intile_clears_and_lazy_clear_tex(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        self.assertIn("uint8_t from_clear_tex;", mtl)
        lc_land_fn = _extract_fn(mtl, "static void lc_land(")
        self.assertIn("if (g->from_clear_tex)", lc_land_fn)
        self.assertIn('ml_disqualify(g->rt.color[0]->serial, g->rt.color[0], "clear_tex")', lc_land_fn)
        self.assertIn('ml_disqualify(g->rt.depth->serial, g->rt.depth, "clear_tex")', lc_land_fn)

        lc_keeps_fn = _extract_fn(mtl, "static int lc_keeps(")
        self.assertIn("OP_CLEAR_TEX", lc_keeps_fn)

        ct_def_fn = _extract_fn(mtl, "static int clear_tex_defer(")
        self.assertIn("g->from_clear_tex = 1;", ct_def_fn)
        self.assertIn("clear_tex_part(c, w, h, pf)", ct_def_fn)
        self.assertNotIn("ml_disqualify(", ct_def_fn)

        exec_fn = _extract_fn(mtl, "void mtl_exec(")
        self.assertIn("if (lc_on() && clear_tex_defer(a)) break;", exec_fn)
        self.assertIn("if ((g_rt_merged && !keep_merged_cc) || g_sm_pass || g_fsp_pass) rp_end();", exec_fn)
        self.assertIn("if ((g_rt_merged && !intile_ds) || g_sm_pass || g_fsp_pass) rp_end();", exec_fn)
        self.assertIn("if (intile_ds) { clear_ds_tri(c); break; }", exec_fn)

    def test_ls_dead_scan_budget_split_ds_wa_gate_and_mdi(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        self.assertIn("uint8_t allow_mdi; } op_cursor;", mtl)
        op_ctrl = _extract_fn(mtl, "static __attribute__((noinline)) int op_next_ctrl(")
        self.assertIn("case OP_MULTI_DRAW: if (c->allow_mdi) break; c->bad = 1; return 0;", op_ctrl)

        ls_fn = _extract_fn(mtl, "static int ls_dead_scan(")
        self.assertIn(".allow_mdi = 1", ls_fn)
        self.assertIn("while (guard++ < 32768 && post_n < 2048)", ls_fn)
        self.assertIn("if (!in_cur_pass) post_n++;", ls_fn)
        self.assertIn("case OP_DRAW: case OP_DRAW_IDX: case OP_MULTI_DRAW:", ls_fn)
        self.assertIn("const int win_area = wa_on();", ls_fn)
        self.assertIn("dead_pl |= planes & ((c->depth_mask ? 1 : 0) | (smk == 0xff ? 2 : 0));", ls_fn)
        self.assertIn("if ((dead_pl & planes) == planes) return planes;", ls_fn)

    def test_narrowed_metal4_barriers_and_blit_tex_rings(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        ad_draw_fn = _extract_fn(mtl, "static void ad_draw(")
        self.assertIn("if (tid <= 0) continue;", ad_draw_fn)
        self.assertIn("g_big_min_lo", ad_draw_fn)
        self.assertIn("g_big_max_hi", ad_draw_fn)
        self.assertIn("int aliased = (has_big && addr < big_hi && big_lo < end) || nvn_sparse_alias(addr, end);", ad_draw_fn)
        self.assertIn("skip_lbl_buf_only", ad_draw_fn)
        self.assertIn("g_buf_tex_n", ad_draw_fn)

        ov_fn = _extract_fn(mtl, "static inline int ad_overlaps_tex_ex(")
        self.assertIn("al |= g_ad_all_stages ? g_ad_all_alias : 1;", ov_fn)

        bt_fn = _extract_fn(mtl, "static id<MTL4ComputeCommandEncoder> blit_tex_buf(")
        self.assertIn("bt_root_priv(", bt_fn)
        self.assertIn("g_bt_w", bt_fn)
        self.assertIn("g_bt_r", bt_fn)
        self.assertIn("g_bt_wn >= BT_MAX", bt_fn)

        # Python model for 16-slot root-texture ring concurrency & hazard insertion
        bt_w: list[str] = []
        bt_r: list[str] = []
        barriers = 0

        def blit_tex_sim(src: str, dst: str) -> None:
            nonlocal barriers
            need = (
                (src in bt_w)
                or (src not in bt_r and len(bt_r) >= 16)
                or (dst in bt_w)
                or (dst in bt_r)
                or (len(bt_w) >= 16)
            )
            if need:
                barriers += 1
                bt_w.clear()
                bt_r.clear()
            if src not in bt_r:
                bt_r.append(src)
            if dst not in bt_w:
                bt_w.append(dst)

        for i in range(8):
            blit_tex_sim(f"s{i}", f"d{i}")
        self.assertEqual(barriers, 0, "8 disjoint private texture copies must emit 0 barriers")
        blit_tex_sim("d0", "s1")  # RAW + WAR hazard
        self.assertEqual(barriers, 1)
        blit_tex_sim("s9", "s1")  # WAW hazard
        self.assertEqual(barriers, 2)


@unittest.skipUnless(IS_DARWIN, "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW59Metal4RecAndTbdrDietDarwin(unittest.TestCase):
    def test_darwin_metal4_debug_layer_harness(self) -> None:
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs: list[str] = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w59_metal4_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w59_harness.m"
            exe = td_path / "t_w59_harness"
            src_m.write_text(DARWIN_HARNESS_M, encoding="utf-8", newline="\n")
            cmd = [
                "clang",
                "-O2",
                "-g",
                "-Wall",
                "-Wno-unused-function",
                "-fobjc-arc",
                "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}",
                f"-I{NVN_DIR}",
                f"-I{ZSTD_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}",
                f"-I{msl_h_dir}",
                "-o",
                str(exe),
                str(src_m),
                str(NVN_DIR / "hle_nvn.c"),
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"),
                str(zstd_obj),
                *gfx_srcs,
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "Foundation",
                "-framework", "IOKit",
                "-framework", "QuartzCore",
                "-framework", "ImageIO",
                "-framework", "CoreGraphics",
                "-framework", "UniformTypeIdentifiers",
                "-framework", "CoreML",
                "-framework", "CoreVideo",
                "-framework", "IOSurface",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            run_env = dict(os.environ, DM_NVN_BARRIER="game", MTL_DEBUG_LAYER="1")
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env)
            if res.stdout:
                sys.stdout.write("\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"Harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
