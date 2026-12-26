#!/usr/bin/env python3
"""Wave 62 Track 3 (W62-3) verification suite:
1. Parallel 2-P-Core Metal 4 rec_t (RO_*) Pass-Boundary Encoding
2. Lazy Runtime Verified Non-Data Lossy RT Promotion (lsy_promote)
3. Clean-Frame-Boundary Dynamic Non-DRS Live RT Resize (1.50x -> 1.25x -> 1.00x)
4. dmsh_fetch Runtime MTL_DEBUG_LAYER=1 Guards
5. OOT & P5R Live-Gameplay Metal Fixes (fwire_q Tier-0 QoS, DRS +-3 aspect rounding, gentle unheld shared sweep)
"""

from __future__ import annotations

import os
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
NVN_REC_H = NVN_DIR / "nvn_rec.h"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_NDVE_INC = NVN_DIR / "nvn_ndve.inc"
NVN_AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
NVN_FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
THIS_FILE = Path(__file__).resolve()

OWNED_FILES = [
    NVN_REC_H,
    NVN_MTL_M,
    NVN_NDVE_INC,
    NVN_AUTOHDR_INC,
    NVN_FRAMEGEN_INC,
    THIS_FILE,
]


def _extract_fn(text: str, sig: str) -> str:
    start = 0
    while True:
        idx = text.find(sig, start)
        if idx < 0:
            raise AssertionError(f"Missing signature: {sig!r}")
        brace = text.find("{", idx)
        semi = text.find(";", idx)
        if brace < 0:
            raise AssertionError(f"Missing opening brace for: {sig!r}")
        if semi >= 0 and semi < brace:
            start = semi + 1
            continue
        depth = 0
        for pos in range(brace, len(text)):
            ch = text[pos]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return text[idx : pos + 1]
        raise AssertionError(f"Unbalanced braces for: {sig!r}")


class TestW62StaticInvariants(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for path in OWNED_FILES:
            raw = path.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {path}")

    def test_env_switches_unchanged(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_task1_parallel_rec_encoding_structure(self) -> None:
        rec = NVN_REC_H.read_text(encoding="utf-8")
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        self.assertIn("g_alloc4_aux[ALLOC_MAX]", mtl)
        self.assertIn("rx_alloc_aux_for(", mtl)
        self.assertIn("typedef struct {", rec)
        self.assertIn("rx_ctx_t;", rec)
        self.assertIn("rx_tab_snap_t;", rec)
        self.assertIn("g_rx_tabs[RX_TAB_MAX]", rec)
        self.assertIn("g_rx_tabs_aux[RX_TAB_MAX]", rec)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_rx_par_commits, 0);", rec)
        self.assertIn("QOS_CLASS_USER_INTERACTIVE", _extract_fn(rec, "static dispatch_queue_t rx_par_q(void)"))
        self.assertIn("static int rec_pick_par_split(", rec)
        self.assertIn("static void rec_run_one(rx_ctx_t *ctx, const rec_t *r)", rec)
        par_fn = _extract_fn(rec, "static int rx_exec_par_span(")
        self.assertIn("rca_queue_guard(", par_fn)
        self.assertIn("[g_q4 commit:cbs count:2 options:o]", par_fn)
        self.assertIn("atomic_fetch_add_explicit(&g_rx_made, 1, memory_order_release);", par_fn)
        self.assertIn("atomic_fetch_add_explicit(&g_rx_par_commits, 1, memory_order_release);", par_fn)
        self.assertIn("if (g_rb_nfree < dm_gov_rec_free_cap(REC_FREE_CAP))", rec)

    def test_task2_lossy_promote_structure(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        ndve = NVN_NDVE_INC.read_text(encoding="utf-8")

        self.assertIn("enum { LSY_PROF_CAP = 256 };", mtl)
        self.assertIn("static lsy_prof_ent g_lsy_prof[LSY_PROF_CAP];", mtl)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_lossy_made, 0);", mtl)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_lossy_promoted, 0);", mtl)
        promo = _extract_fn(mtl, "static id<MTLTexture> lsy_promote(")
        self.assertIn("MTLTextureCompressionTypeLossy", promo)
        self.assertIn("tex_names_move(base, lossy, t->serial, 1, &shared)", promo)
        self.assertIn("tu_transfer(lossy, &old_tu)", promo)
        self.assertIn("defer_obj_release(base);", promo)
        self.assertIn("g_lossy_made", promo)
        self.assertIn("g_lossy_promoted", promo)
        self.assertIn("lsy_prof_disq(", ndve)

    def test_task3_dynamic_live_scale_structure(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        fg = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")

        self.assertIn("static float g_native_scale = 1.0f;", mtl)
        self.assertIn("DM_LINE(_Atomic float, g_native_scale_eff, 0.0f);", mtl)
        self.assertIn("DM_LINE(_Atomic float, g_native_scale_req, 0.0f);", mtl)
        self.assertIn("float mtl_native_scale_ceiling(void);", mtl)
        self.assertIn("float mtl_native_scale_now(void);", mtl)
        self.assertIn("int mtl_set_native_scale_target(float target_scale);", mtl)
        self.assertIn("static nvn_hmap g_ns_rts", mtl)
        resize_fn = _extract_fn(mtl, "void ns_live_resize_tick(void)")
        self.assertIn("#ifdef NX_GOV_HOST_SCALE_API", resize_fn)
        self.assertIn("nvn_wa_reset(&g_wa);", resize_fn)
        self.assertIn("fb_trim(", resize_fn)
        self.assertIn("snap_shrink_on_scale_down()", resize_fn)
        self.assertIn("copy_t2t_draw(", resize_fn)
        self.assertIn("tex_zero_fill(", resize_fn)
        self.assertIn("tex_names_move(", resize_fn)
        self.assertIn("mtl_native_scale_now()", ah)
        self.assertIn("mtl_native_scale_now()", fg)
        self.assertIn("fabs((double)g_fg_dc_rect[i][2] - (double)gw * (double)g_native_scale) <= 2.0", fg)

    def test_task4_dmsh_fetch_validation_guards(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fb_fn = _extract_fn(mtl, "static int fb_tile_plan(")
        self.assertIn("g_pass.samples > 1", fb_fn)
        self.assertIn("g_pass.c_level[k]", fb_fn)
        self.assertIn("g_pass.c_slice[k]", fb_fn)
        self.assertIn("pso_cls(&ck, fs, 1, &cls_bits) != 0", fb_fn)

        warm_fn = _extract_fn(mtl, "static void warm_task_(WarmTask *t)")
        self.assertIn("sk.k.samples > 1 || pso_cls(&sk.k, fs, sk.merged, &cls_bits) != 0", warm_fn)

        pso_fn = _extract_fn(mtl, "static MTLRenderPipelineDescriptor *pso_desc(")
        self.assertEqual(pso_fn.count("(!fsfn || merged)"), 3)

    def test_task5_oot_p5r_live_gameplay_fixes(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fw_fn = _extract_fn(mtl, "static dispatch_queue_t fwire_q(void)")
        self.assertIn("QOS_CLASS_USER_INITIATED, -2", fw_fn)
        self.assertNotIn("QOS_CLASS_UTILITY", fw_fn)
        self.assertIn("mtl_is_2p_ios() && __atomic_load_n(&g_present_n", fw_fn)
        self.assertIn("t_rca_role == 1 && !atomic_load_explicit(&g_rca_guard_waiters, memory_order_relaxed)", fw_fn)

        rg_fn = _extract_fn(mtl, "static void rca_queue_guard(uint64_t seq)")
        self.assertIn("g_rca_guard_waiters", rg_fn)

        uq_fn = _extract_fn(mtl, "static int upgrade_learn_query(")
        un_fn = _extract_fn(mtl, "static void upgrade_learn_note(")
        self.assertIn("abs((int)e->aspect_q8 - (int)aq8) <= 3", uq_fn)
        self.assertIn("abs((int)e->aspect_q8 - (int)aq8) <= 3", un_fn)
        self.assertIn("e->first_w != t->d.width || e->first_h != t->d.height", un_fn)

        si_fn = _extract_fn(mtl, "static void shared_idle_commit(void)")
        self.assertIn("si_press_params(avail, &sip_idle, &sip_max, &sip_drop);", si_fn)
        self.assertIn("shared_idle_locked_ex(2, sip_idle, sip_max, sip_drop, g_fence + 1, held, &sip_bytes)", si_fn)


DARWIN_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nvn_mtl.m"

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

static void read_rgba8_px(id<MTLTexture> tex, NSUInteger x, NSUInteger y, uint8_t out[4]) {
    id<MTLBuffer> rb = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    NvOnce *o = once_new(1);
    once_use(o, tex);
    once_use(o, rb);
    id<MTL4ComputeCommandEncoder> ce = once_copy(o);
    [ce copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0)
             sourceSize:MTLSizeMake(1, 1, 1) toBuffer:rb destinationOffset:0
     destinationBytesPerRow:16 destinationBytesPerImage:16];
    once_end(o, ce);
    once_wait(o);
    memcpy(out, rb.contents, 4);
}

static void test_parallel_2cb_rec_encoding(void) {
    // Compile a minimal Metal 4 render pipeline reading a float4 color from buffer(0)
    NSError *err = nil;
    NSString *msl =
        @"#include <metal_stdlib>\n"
        @"using namespace metal;\n"
        @"struct VOut { float4 pos [[position]]; };\n"
        @"vertex VOut vmain(uint vid [[vertex_id]]) {\n"
        @"    float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };\n"
        @"    VOut o; o.pos = float4(p[vid % 3], 0.0f, 1.0f); return o;\n"
        @"}\n"
        @"fragment float4 fmain(constant float4 *col [[buffer(0)]]) { return *col; }\n";
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:msl options:nil error:&err];
    CHECK("par: shader library built", lib != nil);
    if (!lib) return;

    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    MTL4LibraryFunctionDescriptor *vf = [MTL4LibraryFunctionDescriptor new];
    vf.library = lib; vf.name = @"vmain";
    MTL4LibraryFunctionDescriptor *ff = [MTL4LibraryFunctionDescriptor new];
    ff.library = lib; ff.name = @"fmain";
    rpd.vertexFunctionDescriptor = vf;
    rpd.fragmentFunctionDescriptor = ff;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pso = [mtl_comp4() newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&err];
    CHECK("par: Metal 4 render PSO built", pso != nil);
    if (!pso) return;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> rt0 = [g_dev newTextureWithDescriptor:td];
    id<MTLTexture> rt1 = [g_dev newTextureWithDescriptor:td];
    res_add(rt0); res_add(rt1);

    id<MTLBuffer> cbuf0 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> cbuf1 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    float col0[4] = { 1.0f, 0.0f, 0.0f, 1.0f };
    float col1[4] = { 0.0f, 1.0f, 0.0f, 1.0f };
    memcpy(cbuf0.contents, col0, sizeof col0);
    memcpy(cbuf1.contents, col1, sizeof col1);
    res_add(cbuf0); res_add(cbuf1);
    res_commit();

    // Register argument table with exact descriptor so g_rx_tabs_aux creates a matching twin
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 4; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> real_ft = [g_dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK("par: arg table created", real_ft != nil);
    if (!real_ft) return;
    rx_tab_register(real_ft, atd);
    uint64_t ft_ptr = (uint64_t)(uintptr_t)(__bridge void *)real_ft;

    MTL4RenderPassDescriptor *pd0 = [MTL4RenderPassDescriptor new];
    pd0.colorAttachments[0].texture = rt0;
    pd0.colorAttachments[0].loadAction = MTLLoadActionClear;
    pd0.colorAttachments[0].storeAction = MTLStoreActionStore;
    pd0.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);

    MTL4RenderPassDescriptor *pd1 = [MTL4RenderPassDescriptor new];
    pd1.colorAttachments[0].texture = rt1;
    pd1.colorAttachments[0].loadAction = MTLLoadActionClear;
    pd1.colorAttachments[0].storeAction = MTLStoreActionStore;
    pd1.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);

    // Ensure g_alloc4[0] is reset and clean
    [g_alloc4[0] reset];
    os_unfair_lock_lock(&g_alloc4_aux_lk);
    if (g_alloc4_aux[0]) [g_alloc4_aux[0] reset];
    os_unfair_lock_unlock(&g_alloc4_aux_lk);

    rec_blk *blk = rec_blk_new();
    blk->next = NULL; blk->n = 0;
    #define PUT(op_, nobj_) ({ rec_t *rr_ = &blk->r[blk->n++]; memset(rr_, 0, sizeof *rr_); rr_->op = (op_); rr_->nobj = (nobj_); rr_; })
    PUT(RO_CB_NEW, 0);
    PUT(RO_CB_BEGIN, 1)->a[0] = rec_obj(g_alloc4[0]);

    // Pass 0 (slice 0): write slot 0 = cbuf0, draw 2 times into rt0
    { rec_t *r = PUT(RO_RE_BEGIN, 1); r->a[0] = rec_obj(pd0); r->a[1] = 0; }
    { rec_t *r = PUT(RO_T_ADDR, 0); r->a[0] = ft_ptr; r->a[1] = cbuf0.gpuAddress; r->a[2] = 0; }
    { rec_t *r = PUT(RO_R_TABLE, 0); r->a[0] = ft_ptr; r->a[1] = MTLRenderStageFragment; }
    { rec_t *r = PUT(RO_R_PSO, 1); r->a[0] = rec_obj(pso); }
    for (int d = 0; d < 2; d++) { rec_t *r = PUT(RO_R_DRAW, 0); r->a[0] = MTLPrimitiveTypeTriangle; r->a[1] = 0; r->a[2] = 3; }
    PUT(RO_END, 0);

    // Pass 1 (slice 1): inherits slot 0 from snap1, updates slot 0 = cbuf1 + slot 1 = cbuf0, draws 2 times into rt1
    { rec_t *r = PUT(RO_RE_BEGIN, 1); r->a[0] = rec_obj(pd1); r->a[1] = 0; }
    { rec_t *r = PUT(RO_T_ADDR, 0); r->a[0] = ft_ptr; r->a[1] = cbuf1.gpuAddress; r->a[2] = 0; }
    { rec_t *r = PUT(RO_T_ADDR, 0); r->a[0] = ft_ptr; r->a[1] = cbuf0.gpuAddress; r->a[2] = 1; }
    { rec_t *r = PUT(RO_R_TABLE, 0); r->a[0] = ft_ptr; r->a[1] = MTLRenderStageFragment; }
    { rec_t *r = PUT(RO_R_PSO, 1); r->a[0] = rec_obj(pso); }
    for (int d = 0; d < 2; d++) { rec_t *r = PUT(RO_R_DRAW, 0); r->a[0] = MTLPrimitiveTypeTriangle; r->a[1] = 0; r->a[2] = 3; }
    PUT(RO_END, 0);

    PUT(RO_CB_END, 0);
    __block _Atomic int fb_called = 0;
    DmCommitFB *fb = [DmCommitFB new];
    [fb addFeedbackHandler:^(id<MTL4CommitFeedback> f) { (void)f; atomic_store(&fb_called, 1); }];
    { rec_t *r = PUT(RO_COMMIT, 1); r->a[0] = rec_obj(fb); r->a[2] = 0; r->a[5] = 0; r->a[6] = res_seq_now(); }
    #undef PUT

    // Check split heuristic rejections before running live split
    const rec_t *ptrs[64];
    for (int i = 0; i < blk->n; i++) ptrs[i] = &blk->r[i];
    int split_i = -1, tot_d = 0, s0_d = 0, s1_d = 0;
    rec_par_set_thresholds(1200, 300);
    CHECK("par: default 1200-draw threshold rejects 4-draw CB", rec_pick_par_split(ptrs, 1, blk->n - 2, &split_i, &tot_d, &s0_d, &s1_d) == 0);

    rec_par_set_thresholds(4, 2);
    atomic_store(&dm_thermal_level_line_.v, 2);
    CHECK("par: thermal >= 2 blocks parallel split", rec_pick_par_split(ptrs, 1, blk->n - 2, &split_i, &tot_d, &s0_d, &s1_d) == 0);
    atomic_store(&dm_thermal_level_line_.v, 0);

    CHECK("par: rec_pick_par_split finds exact Pass 1 boundary",
          rec_pick_par_split(ptrs, 1, blk->n - 2, &split_i, &tot_d, &s0_d, &s1_d) == 1 && tot_d == 4 && s0_d == 2 && s1_d == 2 && ptrs[split_i]->op == RO_RE_BEGIN);

    // Impure record in slice 1 must reject split
    rec_t fake_ce = { .op = RO_CE_BEGIN, .nobj = 0 };
    const rec_t *impure[64];
    for (int i = 0; i < blk->n; i++) impure[i] = ptrs[i];
    impure[split_i + 1] = &fake_ce;
    CHECK("par: impure compute record in slice 1 rejected", rec_pick_par_split(impure, 1, blk->n - 2, &split_i, NULL, NULL, NULL) == 0);

    // Execute live parallel 2-CB encoding + atomic 2-CB commit under MTL_DEBUG_LAYER=1
    uint64_t made0 = atomic_load(&g_rx_made);
    uint64_t par0 = atomic_load(&g_rx_par_commits);
    rec_exec_blocks(blk);
    free(blk);
    mtl_drain();

    CHECK("par: g_rx_par_commits incremented by +1", atomic_load(&g_rx_par_commits) == par0 + 1);
    CHECK("par: g_rx_made incremented by +1 (NOT +2)", atomic_load(&g_rx_made) == made0 + 1);
    CHECK("par: feedback handler ran", atomic_load(&fb_called) == 1);

    uint8_t px0[4] = {0}, px1[4] = {0};
    read_rgba8_px(rt0, 32, 32, px0);
    read_rgba8_px(rt1, 32, 32, px1);
    CHECK("par: rt0 rendered red from cb0 on dm-encode", px0[0] == 255 && px0[1] == 0 && px0[2] == 0 && px0[3] == 255);
    CHECK("par: rt1 rendered green from cb1 on g_rx_par_q", px1[0] == 0 && px1[1] == 255 && px1[2] == 0 && px1[3] == 255);

    int ti = rx_tab_find(ft_ptr);
    CHECK("par: slice 1 table writes synced back to g_rx_tab_shadow",
          ti >= 0 && g_rx_tab_shadow.t[ti].buf[0] == cbuf1.gpuAddress && g_rx_tab_shadow.t[ti].buf[1] == cbuf0.gpuAddress);

    rec_par_set_thresholds(1200, 300);
    res_remove(rt0); res_remove(rt1); res_remove(cbuf0); res_remove(cbuf1); res_commit();
}

static void test_lsy_promote_runtime_proof(void) {
    setenv("DM_NVN_LOSSY", "1", 1);
    setenv("DM_NVN_PCM", "0", 1);
    atomic_store(&g_lossy_read_ns, 0);
    atomic_store(&g_lossy_mode, -1);
    atomic_store(&g_lossy_gpu, -1);

    pool_t lp = { .magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE };
    tex_t tc = {0}, td = {0};
    tc.magic = td.magic = MAGIC('T', 'E', 'X', 0);
    tc.serial = 620101; td.serial = 620102;
    tc.pool = td.pool = &lp;
    tc.off = 0x1000000; td.off = 0x2000000;
    tc.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 1280, .height = 720, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE };
    td.d = tc.d;
    mtl_tex_init(&tc); mtl_tex_init(&td);

    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();
    id<MTLTexture> mt_c = tex_mtl(&tc);
    id<MTLTexture> mt_d = tex_mtl(&td);
    mtl_sub_commit(); mtl_drain();

    CHECK("lsy: linear RGBA8 starts lossless under DM_NVN_LOSSY=1", mt_c && mt_c.compressionType == MTLTextureCompressionTypeLossless);
    CHECK("lsy: data linear RGBA8 starts lossless under DM_NVN_LOSSY=1", mt_d && mt_d.compressionType == MTLTextureCompressionTypeLossless);

    // Proof across 3 distinct frames for tc; disqualify td
    for (uint64_t f = 10; f < 13; f++) {
        atomic_store(&g_cur_frame, f);
        lsy_prof_note_color(tc.serial, 1);
        lsy_prof_note_color(td.serial, 1);
    }
    lsy_prof_disq(td.serial);

    uint64_t prom0 = atomic_load(&g_lossy_promoted);
    uint64_t made0 = atomic_load(&g_lossy_made);
    uint64_t orig_sz = mt_c.allocatedSize;

    mtl_sub_begin();
    id<MTLTexture> res_c = lsy_promote(&tc, mt_c);
    id<MTLTexture> res_d = lsy_promote(&td, mt_d);
    mtl_sub_commit(); mtl_drain();

    if (lossy_gpu()) {
        CHECK("lsy: proven color RT promoted zero-copy to Lossy", res_c && res_c != mt_c && res_c.compressionType == MTLTextureCompressionTypeLossy);
        CHECK("lsy: promoted texture footprint <= 60% of lossless", res_c.allocatedSize * 10 <= orig_sz * 6);
        CHECK("lsy: g_lossy_promoted and g_lossy_made incremented", atomic_load(&g_lossy_promoted) == prom0 + 1 && atomic_load(&g_lossy_made) == made0 + 1);
        CHECK("lsy: serial lookup resolves to promoted lossy texture", tex_get(tc.serial) == res_c);
    } else {
        CHECK("lsy: non-lossy GPU stays lossless", res_c == mt_c);
    }
    CHECK("lsy: disqualified RT never promoted", res_d == mt_d && res_d.compressionType == MTLTextureCompressionTypeLossless);

    mtl_tex_release(&tc); mtl_tex_release(&td); mtl_drain();
}

static void test_live_non_drs_rt_resize(void) {
    g_native_scale = 1.50f;
    g_native_scale_init = 1;
    atomic_store(&g_native_scale_eff, 1.50f);
    atomic_store(&g_native_scale_req, 1.50f);

    CHECK("scale: ceiling is 1.50f and now is 1.50f",
          fabsf(mtl_native_scale_ceiling() - 1.50f) < 1e-4f && fabsf(mtl_native_scale_now() - 1.50f) < 1e-4f);

    pool_t lp = { .magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE };
    tex_t tcol = {0}, tdep = {0};
    tcol.magic = tdep.magic = MAGIC('T', 'E', 'X', 0);
    tcol.serial = 620201; tdep.serial = 620202;
    tcol.pool = tdep.pool = &lp;
    tcol.off = 0x3000000; tdep.off = 0x4000000;
    tcol.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 640, .height = 360, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE };
    tdep.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_DEPTH32F, .width = 640, .height = 360, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE };
    mtl_tex_init(&tcol); mtl_tex_init(&tdep);

    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();
    id<MTLTexture> c0 = tex_mtl(&tcol);
    id<MTLTexture> d0 = tex_mtl(&tdep);
    // Clear tcol to (64, 128, 192, 255)
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = c0;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(64.0 / 255.0, 128.0 / 255.0, 192.0 / 255.0, 1.0);
    id<MTL4RenderCommandEncoder> re = enc_r_begin_pass(rp);
    m4_end(re);
    mtl_sub_commit(); mtl_drain();

    CHECK("scale: initial 1.50x RTs are 960x540", c0 && c0.width == 960 && c0.height == 540 && d0 && d0.width == 960 && d0.height == 540);

    // Request 1.25x (clamped/quantized)
    CHECK("scale: set target 1.25x returns 1", mtl_set_native_scale_target(1.25f) == 1);
    CHECK("scale: duplicate target 1.25x returns 0", mtl_set_native_scale_target(1.25f) == 0);

    mtl_sub_begin();
    id<MTLTexture> c1 = tex_mtl(&tcol);
    id<MTLTexture> d1 = tex_mtl(&tdep);
    mtl_sub_commit(); mtl_drain();

    CHECK("scale: resized to 1.25x (800x450) with ceiling immutable",
          fabsf(mtl_native_scale_now() - 1.25f) < 1e-4f && fabsf(mtl_native_scale_ceiling() - 1.50f) < 1e-4f &&
          c1 && c1.width == 800 && c1.height == 450 && d1 && d1.width == 800 && d1.height == 450);

    uint8_t px1[4] = {0};
    read_rgba8_px(c1, 400, 225, px1);
    CHECK("scale: 1.50x -> 1.25x preserved color via bilinear resample",
          abs((int)px1[0] - 64) <= 2 && abs((int)px1[1] - 128) <= 2 && abs((int)px1[2] - 192) <= 2 && px1[3] == 255);

    // Step down to 1.00x
    CHECK("scale: set target 1.00x returns 1", mtl_set_native_scale_target(1.00f) == 1);
    mtl_sub_begin();
    id<MTLTexture> c2 = tex_mtl(&tcol);
    id<MTLTexture> d2 = tex_mtl(&tdep);
    mtl_sub_commit(); mtl_drain();

    CHECK("scale: resized to 1.00x (640x360)",
          fabsf(mtl_native_scale_now() - 1.00f) < 1e-4f &&
          c2 && c2.width == 640 && c2.height == 360 && d2 && d2.width == 640 && d2.height == 360);

    uint8_t px2[4] = {0};
    read_rgba8_px(c2, 320, 180, px2);
    CHECK("scale: 1.25x -> 1.00x preserved color via bilinear resample",
          abs((int)px2[0] - 64) <= 2 && abs((int)px2[1] - 128) <= 2 && abs((int)px2[2] - 192) <= 2 && px2[3] == 255);

    mtl_tex_release(&tcol); mtl_tex_release(&tdep); mtl_drain();
    g_native_scale = 1.0f;
    atomic_store(&g_native_scale_eff, 1.0f);
    atomic_store(&g_native_scale_req, 1.0f);
}

static void test_oot_drs_aspect_tolerance_and_fwire_qos(void) {
    pool_t p = { .magic = MAGIC('P', 'O', 'O', 'L') };
    tex_t a = {0}, b = {0}, c = {0}, bad = {0};
    a.pool = b.pool = c.pool = bad.pool = &p;
    // Same (pool, off) but different dimensions (DRS alias family), with +-1..+-3 aspect_q8 rounding
    a.off = b.off = 0x5000000;
    c.off = 0x6000000;
    bad.off = 0x7000000;
    a.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_R11G11B10F, .width = 1280, .height = 720 };   // aspect_q8 = 455
    b.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_R11G11B10F, .width = 1148, .height = 648 };   // aspect_q8 = 454 (diff -1)
    c.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_R11G11B10F, .width = 1024, .height = 578 };   // aspect_q8 = 453 (diff -2)
    bad.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_R11G11B10F, .width = 1024, .height = 512 }; // aspect_q8 = 512 (diff +57)

    upgrade_learn_note(&a, MTLTextureUsageShaderWrite, MTLPixelFormatInvalid);
    upgrade_learn_note(&b, MTLTextureUsageShaderWrite, MTLPixelFormatInvalid);
    MTLTextureUsage u = 0; MTLPixelFormat apf = MTLPixelFormatInvalid;
    int hit_c = upgrade_learn_query(&c, &u, &apf);
    CHECK("drs: +-3 aspect_q8 rounding + same-offset dim change promotes and matches", hit_c == 1 && (u & MTLTextureUsageShaderWrite) != 0);
    MTLTextureUsage u_bad = 0;
    int hit_bad = upgrade_learn_query(&bad, &u_bad, &apf);
    CHECK("drs: out-of-tolerance aspect ratio does not match", hit_bad == 0);

    // fwire_q Tier-0 check
    dispatch_queue_t q_normal = fwire_q();
    t_rca_role = 1;
    atomic_store(&g_rca_guard_waiters, 1);
    dispatch_queue_t q_wait = fwire_q();
    atomic_store(&g_rca_guard_waiters, 0);
    t_rca_role = 0;
    CHECK("fwire_q: returns high-priority queue when rca_queue_guard is waiting", q_normal != nil && q_wait == q_normal);
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        test_parallel_2cb_rec_encoding();
        test_lsy_promote_runtime_proof();
        test_live_non_drs_rt_resize();
        test_oot_drs_aspect_tolerance_and_fwire_qos();
        printf("PASS W62-3 Darwin Metal 4 harness (%d passed, %d failed)\n", g_pass_cnt, g_fail_cnt);
        return g_fail_cnt ? 1 : 0;
    }
}
"""


@unittest.skipUnless(sys.platform == "darwin", "Live Metal 4 GPU harness requires macOS arm64")
class TestW62DarwinMetal4Live(unittest.TestCase):
    def test_w62_metal4_live_debug_layer(self) -> None:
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

        with tempfile.TemporaryDirectory(prefix="w62_metal4_") as td:
            tdir = Path(td)
            src = tdir / "t_w62_harness.m"
            exe = tdir / "t_w62_harness"
            src.write_text(DARWIN_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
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
                    str(src),
                    str(NVN_DIR / "hle_nvn.c"),
                    str(HOST_DIR / "crash.c"),
                    str(HOST_DIR / "hle_bigstack.c"),
                    str(GFX_TESTS_DIR / "t_host_stubs.c"),
                    str(zstd_obj),
                    *gfx_srcs,
                    "-framework",
                    "Metal",
                    "-framework",
                    "MetalFX",
                    "-framework",
                    "Foundation",
                    "-framework",
                    "IOKit",
                    "-framework",
                    "QuartzCore",
                    "-framework",
                    "ImageIO",
                    "-framework",
                    "CoreGraphics",
                    "-framework",
                    "UniformTypeIdentifiers",
                    "-framework",
                    "CoreML",
                    "-framework",
                    "CoreVideo",
                    "-framework",
                    "IOSurface",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)

            run_env = dict(os.environ, DM_NVN_BARRIER="game", MTL_DEBUG_LAYER="1")
            run = subprocess.run([str(exe)], env=run_env, capture_output=True, text=True, timeout=120)
            if run.stdout:
                sys.stdout.write("\n" + run.stdout)
                sys.stdout.flush()
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("PASS W62-3 Darwin Metal 4 harness", run.stdout)
            self.assertIn("0 failed", run.stdout)


if __name__ == "__main__":
    unittest.main()
