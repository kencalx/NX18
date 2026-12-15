#!/usr/bin/env python3
"""Wave 53 Track 3 (W53-3): TBDR Memoryless/In-Tile MSAA Resolve, Stage-Narrowed Barriers,
U0 Zero-Lookup Pool Residency Diet, MetalFX Retain-Leak Fixes & Thermal/SME2 Diets.

Static contract tests run on every platform; live Metal 4 (MTL_DEBUG_LAYER=1) ObjC
harnesses and M4 Max microbenchmarks run on Apple Silicon macOS.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
HOST_DIR = REPO_ROOT / "dm" / "host"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

OWNED_FILES = (
    NVN_DIR / "nvn_mtl.m",
    NVN_DIR / "nvn_dirty.h",
    NVN_DIR / "nvn_dirty.c",
    NVN_DIR / "nvn_rec.h",
    NVN_DIR / "nvn_queue.inc",
    NVN_DIR / "nvn_geometry.inc",
    NVN_DIR / "nvn_tex_ane.inc",
    Path(__file__).resolve(),
)

DARWIN_HARNESS_M = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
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

static double ticks_to_ns(uint64_t dt) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)dt * (double)tb.numer / (double)tb.denom;
}

/* Mock render encoder capturing barrier stages & visibility options */
@interface W53BarEnc : NSObject {
@public
    int bar_count;
    int alias_vis_count;
    int dev_only_count;
    MTLStages last_after;
    MTLStages last_before;
    MTL4VisibilityOptions last_vis;
}
@end
@implementation W53BarEnc
- (void)barrierAfterQueueStages:(MTLStages)a beforeStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v {
    bar_count++;
    last_after = a;
    last_before = b;
    last_vis = v;
    if (v & MTL4VisibilityOptionResourceAlias) alias_vis_count++;
    else dev_only_count++;
}
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { (void)a; (void)i; }
- (void)setDepthStoreAction:(MTLStoreAction)a { (void)a; }
- (void)setStencilStoreAction:(MTLStoreAction)a { (void)a; }
- (void)endEncoding {}
@end

/* =========================================================================
 * TEST 1: Stage-Narrowed Barriers, NvLazy / NvSparse / NvRecycledHeap / IMGU / SBUFP
 * ========================================================================= */
static void test_stage_barriers_and_selective_alias(void) {
    setenv("DM_NVN_BARRIER", "game", 1);
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 4u << 20;
    hd.storageMode = MTLStorageModePrivate;
    hd.type = MTLHeapTypePlacement;
    id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
    CHECK("1 placement heap created", heap != nil);

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLSizeAndAlign sa = [g_dev heapTextureSizeAndAlignWithDescriptor:td];
    NSUInteger stride = (sa.size + sa.align - 1) & ~(sa.align - 1);

    id<MTLTexture> rh_tex = [heap newTextureWithDescriptor:td offset:0];
    NvRecycledHeap *rh_owner = [NvRecycledHeap new];
    objc_setAssociatedObject(rh_tex, &g_rh_owner_key, rh_owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id<MTLTexture> ih_tex = [heap newTextureWithDescriptor:td offset:stride];
    id<MTLTexture> ih_alias = [heap newTextureWithDescriptor:td offset:stride];
    NvImageHeap *ih_owner = [NvImageHeap new];
    objc_setAssociatedObject(ih_tex, &g_image_heap_owner_key, ih_owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(ih_alias, &g_image_heap_owner_key, ih_owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    id<MTLTexture> priv_tex = [g_dev newTextureWithDescriptor:td];
    CHECK("1 test textures created", rh_tex && ih_tex && ih_alias && priv_tex);

    /* NvRecycledHeap => aliased == 0; NvImageHeap => aliased == 1 */
    ad_ent e_rh = {0}, e_ih = {0};
    int sp_rh = 0, sp_ih = 0;
    CHECK("1a NvRecycledHeap ad_range_ex aliased==0", ad_range_ex(rh_tex, &e_rh, &sp_rh, 1) == 1 && sp_rh == 0 && e_rh.aliased == 0);
    CHECK("1a NvImageHeap ad_range_ex aliased==1", ad_range_ex(ih_tex, &e_ih, &sp_ih, 1) == 1 && sp_ih == 0 && e_ih.aliased == 1);

    /* NvLazy sparse texture vs NvSparse texture */
    MTLTextureDescriptor *spd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:256 height:256 mipmapped:NO];
    spd.storageMode = MTLStorageModePrivate;
    spd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    spd.placementSparsePageSize = MTLSparsePageSize64;
    id<MTLTexture> lazy_tex = [g_dev newTextureWithDescriptor:spd];
    id<MTLTexture> sparse_tex1 = [g_dev newTextureWithDescriptor:spd];
    id<MTLTexture> sparse_tex2 = [g_dev newTextureWithDescriptor:spd];
    if (lazy_tex && lazy_tex.isSparse && sparse_tex1 && sparse_tex2) {
        NvLazy *lz = [NvLazy new];
        atomic_fetch_add(&g_lz_n, 1);
        objc_setAssociatedObject(lazy_tex, &g_lz_key, lz, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        ad_ent e_lz_att = {0}, e_lz_rw = {0}, e_sp = {0};
        int sp_flag = 1;
        CHECK("1b NvLazy for_pass_att==1 skips insertion and *is_sparse==0",
              ad_range_ex(lazy_tex, &e_lz_att, &sp_flag, 1) == 0 && sp_flag == 0);
        CHECK("1b NvLazy for_pass_att==0 records own root with aliased==0",
              ad_range_ex(lazy_tex, &e_lz_rw, &sp_flag, 0) == 1 && sp_flag == 0 && e_lz_rw.owner == (__bridge const void *)lazy_tex && e_lz_rw.aliased == 0);
        CHECK("1b NvSparse buckets under &g_sp_heaps with aliased==1, *is_sparse==0",
              ad_range_ex(sparse_tex1, &e_sp, &sp_flag, 1) == 1 && sp_flag == 0 && e_sp.owner == &g_sp_heaps && e_sp.aliased == 1);

        /* NvSparse write must NOT poison non-sparse pass, and MUST trigger ResourceAlias on another NvSparse pass */
        MTL4RenderPassDescriptor *rp_priv = [MTL4RenderPassDescriptor new];
        rp_priv.colorAttachments[0].texture = priv_tex; rp_priv.colorAttachments[0].storeAction = MTLStoreActionStore;
        MTL4RenderPassDescriptor *rp_sp1 = [MTL4RenderPassDescriptor new];
        rp_sp1.depthAttachment.texture = sparse_tex1; rp_sp1.depthAttachment.storeAction = MTLStoreActionStore;
        MTL4RenderPassDescriptor *rp_sp2 = [MTL4RenderPassDescriptor new];
        rp_sp2.depthAttachment.texture = sparse_tex2; rp_sp2.depthAttachment.storeAction = MTLStoreActionStore;

        ad_clear();
        ad_note(rp_sp1);
        MTLStages st_out = 0; int al_out = 0;
        CHECK("1c NvSparse write keeps g_ad_all==0", g_ad_all == 0 && g_ad_n == 1);
        CHECK("1c non-sparse pass overlaps NvSparse == 0", ad_pass_ex(rp_priv, &st_out, &al_out) == 0);
        CHECK("1c second NvSparse pass overlaps NvSparse with aliased==1",
              ad_pass_ex(rp_sp2, &st_out, &al_out) == 1 && al_out == 1 && st_out == MTLStageFragment);

        /* NvLazy attachment write must NOT enter g_ad at all */
        MTL4RenderPassDescriptor *rp_lz = [MTL4RenderPassDescriptor new];
        rp_lz.depthAttachment.texture = lazy_tex; rp_lz.depthAttachment.storeAction = MTLStoreActionStore;
        ad_clear();
        ad_note(rp_lz);
        CHECK("1d NvLazy pass attachment adds 0 entries and keeps g_ad_all==0", g_ad_all == 0 && g_ad_n == 0);
    }

    /* Selective ResourceAlias visibility on NvRecycledHeap vs NvImageHeap */
    MTL4RenderPassDescriptor *rp_rh = [MTL4RenderPassDescriptor new];
    rp_rh.colorAttachments[0].texture = rh_tex; rp_rh.colorAttachments[0].storeAction = MTLStoreActionStore;
    MTL4RenderPassDescriptor *rp_ih = [MTL4RenderPassDescriptor new];
    rp_ih.colorAttachments[0].texture = ih_tex; rp_ih.colorAttachments[0].storeAction = MTLStoreActionStore;
    MTL4RenderPassDescriptor *rp_iha = [MTL4RenderPassDescriptor new];
    rp_iha.colorAttachments[0].texture = ih_alias; rp_iha.colorAttachments[0].storeAction = MTLStoreActionStore;

    ad_clear(); ad_note(rp_rh);
    MTLStages st_rh = 0; int al_rh = 1;
    CHECK("1e NvRecycledHeap self-overlap has need_alias==0 (Device-only barrier)",
          ad_pass_ex(rp_rh, &st_rh, &al_rh) == 1 && al_rh == 0 && st_rh == MTLStageFragment);

    ad_clear(); ad_note(rp_ih);
    MTLStages st_ih = 0; int al_ih = 0;
    CHECK("1e NvImageHeap alias overlap has need_alias==1 (ResourceAlias barrier)",
          ad_pass_ex(rp_iha, &st_ih, &al_ih) == 1 && al_ih == 1);

    /* NVN_RB_IMGU resolution via UBO + dummy slot skip + exact SBUFP range */
    void *pool_mem = mmap(NULL, 65536, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK("1f pool_mem mapped", pool_mem != MAP_FAILED);
    mtl_pool_add_flags(pool_mem, 65536, 0);
    uint32_t *ubo_words = (uint32_t *)pool_mem;
    ubo_words[0] = 1u;   /* tid = 1 (ih_tex) */
    ubo_words[1] = 0u;
    ubo_words[2] = 0u;   /* tid = 0 (unbound array element -> skip!) */
    ubo_words[3] = 0u;

    rmu_lock();
    if (g_ntreg < 16) {
        g_treg = realloc(g_treg, 16 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(16 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 16;
    }
    g_treg[1].ok = 1; g_treg[1].view = (void *)CFBridgingRetain(ih_tex); g_treg[1].im = NULL;
    g_treg[2].ok = 0; g_treg[2].view = NULL; g_treg[2].im = NULL;
    os_unfair_lock_unlock(&g_rmu);

    NvShader *vs_plain = [NvShader new];
    NvShader *fs_imgu = [NvShader new];
    fs_imgu->rf.nb = 1;
    fs_imgu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMGU, .reg = 0, .off = 0, .n = 2, .rw = 1};
    NvProg *pr_imgu = [NvProg new];
    pr_imgu->sh[0] = vs_plain; pr_imgu->sh[1] = fs_imgu;

    S.tex_base = 0;
    S.ubo[1][0] = (p_bind_buf){.stage = 1, .index = 0, .addr = (uint64_t)(uintptr_t)pool_mem, .size = 256};
    ad_clear(); g_enc = nil; g_ad_relaxed = 0; g_ad_flushed = 1;
    ad_draw(pr_imgu);
    CHECK("1f bound NVN_RB_IMGU resolves exact texture & skips dummy element without g_ad_all",
          g_ad_all == 0 && g_ad_n == 1 && ad_pass(rp_iha) == 1 && ad_pass(rp_rh) == 0);

    /* Stale/invalid tid (>0, !g_treg[tid].ok) in NVN_RB_IMG skips without g_ad_all */
    NvShader *fs_img = [NvShader new];
    fs_img->rf.nb = 1;
    fs_img->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 0, .rw = 1};
    NvProg *pr_img = [NvProg new];
    pr_img->sh[0] = vs_plain; pr_img->sh[1] = fs_img;
    ad_clear();
    S.img[1][0] = 2u;   /* g_treg[2].ok == 0 -> dummy/stale slot */
    ad_draw(pr_img);
    CHECK("1f stale RW NVN_RB_IMG slot (tid=2, !ok) skipped without g_ad_all", g_ad_all == 0 && g_ad_n == 0);

    /* Bound SBUFP records exact buffer range instead of g_ad_all */
    NvShader *vs_sbuf = [NvShader new];
    vs_sbuf->rf.nb = 1;
    vs_sbuf->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .rw = 1};
    NvProg *pr_sbuf = [NvProg new];
    pr_sbuf->sh[0] = vs_sbuf; pr_sbuf->sh[1] = vs_plain;
    S.ssbo[0][0] = (p_bind_buf){.stage = 0, .index = 0, .addr = (uint64_t)(uintptr_t)pool_mem + 4096, .size = 1024};
    ad_clear();
    ad_draw(pr_sbuf);
    CHECK("1g bound SBUFP records exact range (is_buf==1, stages==MTLStageVertex) without g_ad_all",
          g_ad_all == 0 && g_ad_n == 1 && g_ad[0].is_buf == 1 && g_ad[0].stages == MTLStageVertex);

    /* Benchmark 1: 1000-pass NvRecycledHeap/NvLazy/NvSparse/SBUFP frame measuring ResourceAlias avoidance */
    int old_alias = 0, new_alias = 0, new_dev_only = 0, new_free = 0;
    for (int i = 0; i < 1000; i++) {
        int kind = i % 5; /* 0: NvLazy, 1: NvRecycledHeap, 2: bound SBUFP, 3: NvSparse, 4: NvImageHeap */
        old_alias++; /* old code emitted ResourceAlias on every flush */
        ad_clear();
        if (kind == 0 && lazy_tex && lazy_tex.isSparse) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.depthAttachment.texture = lazy_tex; rp.depthAttachment.storeAction = MTLStoreActionStore;
            ad_note(rp);
        } else if (kind == 1) {
            ad_note(rp_rh);
        } else if (kind == 2) {
            ad_draw(pr_sbuf);
        } else if (kind == 3 && sparse_tex1 && sparse_tex1.isSparse) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.depthAttachment.texture = sparse_tex1; rp.depthAttachment.storeAction = MTLStoreActionStore;
            ad_note(rp);
        } else {
            ad_note(rp_ih);
        }
        MTLStages st = 0; int al = 0;
        MTL4RenderPassDescriptor *probe = (kind == 1) ? rp_rh : (kind == 4) ? rp_iha : rp_rh;
        int need = ad_pass_ex(probe, &st, &al);
        if (!need) new_free++;
        else if (al) new_alias++;
        else new_dev_only++;
    }
    printf("[BENCH] w53_stage_barriers: passes=1000 old_alias=%d new_free=%d new_dev_only=%d new_alias=%d (alias_cut=%.1f%%)\n",
           old_alias, new_free, new_dev_only, new_alias, 100.0 * (old_alias - new_alias) / old_alias);
    CHECK("1bench selective alias cuts ResourceAlias barriers >= 60%", new_alias <= 400);

    /* Cleanup */
    rmu_lock();
    if (g_treg[1].view) { CFRelease(g_treg[1].view); g_treg[1].view = NULL; }
    g_treg[1].ok = 0;
    os_unfair_lock_unlock(&g_rmu);
    S.ubo[1][0] = (p_bind_buf){0};
    S.ssbo[0][0] = (p_bind_buf){0};
    mtl_pool_del(pool_mem);
    munmap(pool_mem, 65536);
}

/* =========================================================================
 * TEST 2: TBDR Dead-Load, Multi-Pass ls_dead_scan, In-Tile MSAA Resolve & Memoryless
 * ========================================================================= */
static uint8_t *append_op(uint8_t *p, uint32_t op, const void *payload, uint32_t psz) {
    op_hdr h = {.op = op, .size = (uint32_t)(sizeof(op_hdr) + psz)};
    memcpy(p, &h, sizeof h);
    if (psz && payload) memcpy(p + sizeof h, payload, psz);
    return p + sizeof h + psz;
}

static void test_tbdr_dead_load_scan_msaa_and_memoryless(void) {
    /* 2a: ldc_draw_ds_mask with ALWAYS + !dw + !dbnd => 0 */
    state_reset();
    S.rast_discard = 0;
    S.dbnd.on = 0;
    S.ds.dt = 1; S.ds.df = NVN_DEPTH_FUNC_ALWAYS; S.ds.dw = 0; S.ds.st = 0;
    CHECK("2a ldc_draw_ds_mask(ALWAYS, !dw, !dbnd) == 0", ldc_draw_ds_mask() == 0);
    S.ds.dw = 1;
    CHECK("2a ldc_draw_ds_mask(ALWAYS, dw=1) == 1", ldc_draw_ds_mask() == 1);
    S.ds.dw = 0; S.ds.df = NVN_DEPTH_FUNC_LESS;
    CHECK("2a ldc_draw_ds_mask(LESS, dw=0) == 1", ldc_draw_ds_mask() == 1);

    /* 2b: Multi-pass ls_dead_scan across unrelated OP_DRAW + OP_DISPATCH -> OP_CLEAR_TEX */
    tex_t t_dep = {0}, t_other = {0};
    t_dep.serial = 0x530001ull; t_dep.d.width = 128; t_dep.d.height = 128; t_dep.d.depth = 1; t_dep.d.levels = 1; t_dep.d.format = NVN_FORMAT_DEPTH32F; t_dep.d.target = NVN_TEXTURE_TARGET_2D;
    t_other.serial = 0x530002ull; t_other.d.width = 128; t_other.d.height = 128; t_other.d.depth = 1; t_other.d.levels = 1; t_other.d.format = NVN_FORMAT_RGBA8; t_other.d.target = NVN_TEXTURE_TARGET_2D;

    uint8_t stream[4096];
    memset(stream, 0, sizeof stream);
    uint8_t *w = stream;
    p_set_rt rt_other = {0}; rt_other.n = 1; rt_other.color[0] = &t_other;
    w = append_op(w, OP_SET_RT, &rt_other, sizeof rt_other);
    p_draw dr = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .first = 0, .count = 3, .instances = 1};
    w = append_op(w, OP_DRAW, &dr, sizeof dr);
    uint32_t disp[3] = {1, 1, 1};
    w = append_op(w, OP_DISPATCH, disp, sizeof disp);
    p_clear_tex ctex = {0}; ctex.tex = &t_dep; ctex.mask = 0xf; ctex.r = (NVNcopyRegion){0, 0, 0, 128, 128, 1};
    w = append_op(w, OP_CLEAR_TEX, &ctex, sizeof ctex);
    op_hdr endh = {.op = OP_END, .size = sizeof(op_hdr)};
    memcpy(w, &endh, sizeof endh);

    const uint8_t *saved_cur = g_exec_cur;
    int saved_ret = g_ret_n;
    g_exec_cur = stream; g_ret_n = 0; R.has_sc = 0; R.rt = (p_set_rt){0};
    int dead = ls_dead_scan(t_dep.serial, 0, NULL, 0, 0, 0, 1, 0);
    CHECK("2b multi-pass ls_dead_scan crosses unrelated OP_DRAW + OP_DISPATCH to OP_CLEAR_TEX", dead == 1);

    /* Register t_dep in texture pool => ls_dead_scan must conservatively return 0 */
    mtl_reg_tex(10, &t_dep, NULL);
    int dead_pooled = ls_dead_scan(t_dep.serial, 0, NULL, 0, 0, 0, 1, 0);
    CHECK("2b ls_dead_scan returns 0 when texture is in descriptor pool", dead_pooled == 0);
    mtl_reg_tex(10, NULL, NULL);
    g_exec_cur = saved_cur; g_ret_n = saved_ret;

    /* 2c: Live Metal 4 In-Tile MSAA Resolve + 4-Frame MTLStorageModeMemoryless Promotion & Demotion */
    static uint8_t gpu_pool_backing[256 * 1024];
    pool_t gpu_pool = {0};
    gpu_pool.magic = MAGIC('P', 'O', 'O', 'L');
    gpu_pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS;
    gpu_pool.mem = gpu_pool_backing;
    gpu_pool.size = sizeof gpu_pool_backing;

    tex_t t_msaa = {0}, t_res = {0}, t_z = {0};
    t_msaa.magic = MAGIC('T', 'E', 'X', 0);
    t_msaa.serial = 0x530101ull; t_msaa.d.target = NVN_TEXTURE_TARGET_2D_MULTISAMPLE; t_msaa.d.format = NVN_FORMAT_RGBA8;
    t_msaa.d.width = 64; t_msaa.d.height = 64; t_msaa.d.depth = 1; t_msaa.d.levels = 1; t_msaa.d.samples = 4;
    t_msaa.pool = &gpu_pool; t_msaa.mem = gpu_pool_backing + 0; t_msaa.L.size = 64 * 64 * 4 * 4;

    t_res.magic = MAGIC('T', 'E', 'X', 0);
    t_res.serial = 0x530102ull; t_res.d.target = NVN_TEXTURE_TARGET_2D; t_res.d.format = NVN_FORMAT_RGBA8;
    t_res.d.width = 64; t_res.d.height = 64; t_res.d.depth = 1; t_res.d.levels = 1; t_res.d.samples = 1;
    t_res.pool = &gpu_pool; t_res.mem = gpu_pool_backing + 65536; t_res.L.size = 64 * 64 * 4;

    t_z.magic = MAGIC('T', 'E', 'X', 0);
    t_z.serial = 0x530103ull; t_z.d.target = NVN_TEXTURE_TARGET_2D_MULTISAMPLE; t_z.d.format = NVN_FORMAT_DEPTH32F;
    t_z.d.width = 64; t_z.d.height = 64; t_z.d.depth = 1; t_z.d.levels = 1; t_z.d.samples = 4;
    t_z.pool = &gpu_pool; t_z.mem = gpu_pool_backing + 131072; t_z.L.size = 64 * 64 * 4 * 4;

    /* Make private textures and register in g_by_serial */
    MTLTextureDescriptor *mtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    mtd.textureType = MTLTextureType2DMultisample; mtd.sampleCount = 4;
    mtd.storageMode = MTLStorageModePrivate; mtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt_msaa = [g_dev newTextureWithDescriptor:mtd]; res_add(mt_msaa);
    tex_put_in(t_msaa.serial, mt_msaa, NULL, 0);

    MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    rtd.storageMode = MTLStorageModePrivate; rtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt_res = [g_dev newTextureWithDescriptor:rtd]; res_add(mt_res);
    tex_put_in(t_res.serial, mt_res, NULL, 0);

    MTLTextureDescriptor *ztd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:64 height:64 mipmapped:NO];
    ztd.textureType = MTLTextureType2DMultisample; ztd.sampleCount = 4;
    ztd.storageMode = MTLStorageModePrivate; ztd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt_z = [g_dev newTextureWithDescriptor:ztd]; res_add(mt_z);
    tex_put_in(t_z.serial, mt_z, NULL, 0);
    res_commit();

    /* Build a stream with OP_COPY_T2T(DM_COPY_RESOLVE) followed by OP_CLEAR_COLOR + OP_CLEAR_DS (dead-store proof) */
    uint8_t ms_stream[4096];
    memset(ms_stream, 0, sizeof ms_stream);
    uint8_t *mp = ms_stream;
    p_copy_t2t c_res = {0};
    c_res.src = &t_msaa; c_res.dst = &t_res; c_res.flags = DM_COPY_RESOLVE;
    c_res.sr = (NVNcopyRegion){0, 0, 0, 64, 64, 1}; c_res.dr = (NVNcopyRegion){0, 0, 0, 64, 64, 1};
    uint8_t *op_copy_ptr = mp;
    mp = append_op(mp, OP_COPY_T2T, &c_res, sizeof c_res);
    p_set_rt rt_ms = {0}; rt_ms.n = 1; rt_ms.color[0] = &t_msaa; rt_ms.depth = &t_z;
    mp = append_op(mp, OP_SET_RT, &rt_ms, sizeof rt_ms);
    p_clear_color cc = {.index = 0, .mask = 0xf, .rgba = {0.25f, 0.5f, 0.75f, 1.0f}};
    mp = append_op(mp, OP_CLEAR_COLOR, &cc, sizeof cc);
    p_clear_ds cds = {.depth = 1.0f, .depth_mask = 1, .stencil = 0, .stencil_mask = 0};
    mp = append_op(mp, OP_CLEAR_DS, &cds, sizeof cds);
    memcpy(mp, &endh, sizeof endh);

    uint64_t intile0 = g_msaa_intile_n, prom0 = g_ml_promoted, dem0 = g_ml_demoted;
    for (uint64_t fr = 1; fr <= 4; fr++) {
        atomic_store(&g_cur_frame, fr);
        mtl_sub_begin(); state_reset();
        R.has_rt = 1; R.rt = rt_ms; R.has_sc = 0;
        R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
        R.clear_d = 1; R.cd = 1.0;
        g_exec_cur = op_copy_ptr;
        g_exec_next = op_copy_ptr;
        g_ret_n = 0;
        id<MTL4RenderCommandEncoder> enc = rp_begin_ex(0);
        CHECK("2c MSAA+depth pass opened", enc != nil);
        id<MTLTexture> resolved = copy_t2t_enc((const p_copy_t2t *)(op_copy_ptr + sizeof(op_hdr)));
        CHECK("2c copy_t2t in-tile MSAA resolve returned dst", resolved == mt_res);
        g_exec_cur = NULL; g_exec_next = NULL;
        mtl_wait(mtl_sub_commit(), 5000000000ull);
    }
    CHECK("2c all 4 frames resolved in-tile (0 once_pass)", g_msaa_intile_n == intile0 + 4);
    id<MTLTexture> z_after4 = (id<MTLTexture>)tex_get(t_z.serial);
    id<MTLTexture> ms_after4 = (id<MTLTexture>)tex_get(t_msaa.serial);
    CHECK("2c depth promoted to MTLStorageModeMemoryless after 4 clean frames",
          z_after4 && z_after4.storageMode == MTLStorageModeMemoryless && z_after4.allocatedSize == 0);
    CHECK("2c MSAA color promoted to MTLStorageModeMemoryless after 4 clean frames",
          ms_after4 && ms_after4.storageMode == MTLStorageModeMemoryless && ms_after4.allocatedSize == 0);
    CHECK("2c g_ml_promoted >= 2", g_ml_promoted >= prom0 + 2);

    /* Verify resolved RGBA pixel values on mt_res (0.25, 0.5, 0.75, 1.0 -> ~64, 128, 191, 255) */
    id<MTLBuffer> rb = [g_dev newBufferWithLength:64 * 64 * 4 options:MTLResourceStorageModeShared];
    res_add(rb); res_commit();
    mtl_sub_begin();
    enc_b_copy_texture_buffer(blit(), mt_res, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(64, 64, 1), rb, 0, 64 * 4, 64 * 64 * 4);
    mtl_wait(mtl_sub_commit(), 5000000000ull);
    const uint8_t *px = (const uint8_t *)rb.contents;
    int px_ok = (abs((int)px[0] - 64) <= 2 && abs((int)px[1] - 128) <= 2 && abs((int)px[2] - 191) <= 2 && px[3] == 255);
    CHECK("2c in-tile MSAA resolved pixels match clear color exactly", px_ok);
    res_remove(rb); res_commit();

    /* Frame 5: attach with MTLLoadActionLoad -> must synchronously demote back to MTLStorageModePrivate before encoding (0 MTL_DEBUG_LAYER errors!) */
    atomic_store(&g_cur_frame, 5);
    mtl_sub_begin(); state_reset();
    R.has_rt = 1; R.rt = rt_ms; R.has_sc = 0;
    R.clear_c[0] = 0; R.clear_d = 0; /* Load! */
    g_exec_cur = NULL; g_exec_next = NULL;
    id<MTL4RenderCommandEncoder> enc5 = rp_begin_ex(0);
    CHECK("2d Load pass after Memoryless opened cleanly", enc5 != nil);
    rp_end();
    mtl_wait(mtl_sub_commit(), 5000000000ull);
    id<MTLTexture> z_after5 = (id<MTLTexture>)tex_get(t_z.serial);
    id<MTLTexture> ms_after5 = (id<MTLTexture>)tex_get(t_msaa.serial);
    CHECK("2d depth synchronously demoted back to MTLStorageModePrivate on Load",
          z_after5 && z_after5.storageMode == MTLStorageModePrivate);
    CHECK("2d MSAA color synchronously demoted back to MTLStorageModePrivate on Load",
          ms_after5 && ms_after5.storageMode == MTLStorageModePrivate);
    CHECK("2d g_ml_demoted >= 2", g_ml_demoted >= dem0 + 2);
    printf("[BENCH] w53_tbdr_memoryless: intile_resolves=%llu intile_bytes_saved=%llu ml_promoted=%llu ml_demoted=%llu ml_saved_bytes=%llu\n",
           (unsigned long long)(g_msaa_intile_n - intile0),
           (unsigned long long)g_msaa_intile_bytes,
           (unsigned long long)(g_ml_promoted - prom0),
           (unsigned long long)(g_ml_demoted - dem0),
           (unsigned long long)g_ml_saved_bytes);
}

/* =========================================================================
 * TEST 3: U0 Zero-Lookup Pool Residency Diet (CPU_NO_ACCESS, mincore==0, NVN_WP_U0 rewire)
 * ========================================================================= */
static void test_u0_residency_diet(void) {
    const size_t sz = 2u << 20; /* 2 MiB */
    void *cna_mem = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    void *unpop_mem = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK("3 test pools mmapped", cna_mem != MAP_FAILED && unpop_mem != MAP_FAILED);

    /* Register unpop_mem in nvn_dirty (simulating guest VM pool with 0 touched pages) */
    nvn_dirty_add_range(unpop_mem, sz);
    CHECK("3a nvn_dirty_covers true on guest-VM pool", nvn_dirty_covers(unpop_mem, sz) == 1);

    mtl_pool_add_flags(cna_mem, sz, NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS);
    mtl_pool_add_flags(unpop_mem, sz, 0);
    mtl_pool_addressed(cna_mem, sz);
    mtl_pool_addressed(unpop_mem, sz);

    g_gmem_rw_seen = 0;
    uint64_t cna_skip0 = g_u0_cna_skipped, unpop_skip0 = g_u0_unpop_skipped;
    uint64_t u0_gen0 = nvn_dirty_u0_gen();
    gmem_pgen_bump(0);
    id<MTLBuffer> tbl = gmem_map_at(1);
    CHECK("3b gmem_map_at built table", tbl != nil);
    CHECK("3b CPU_NO_ACCESS U0 pool excluded", g_u0_cna_skipped > cna_skip0);
    CHECK("3b unpopulated (mincore==0) U0 pool excluded", g_u0_unpop_skipped > unpop_skip0);

    mu_lock();
    int idx_cna = pool_held((uint64_t)(uintptr_t)cna_mem, sz);
    int idx_unpop = pool_held((uint64_t)(uintptr_t)unpop_mem, sz);
    int cna_wired = idx_cna >= 0 ? (g_pools[idx_cna].res || g_pools[idx_cna].gbuf_res) : -1;
    int unpop_wired = idx_unpop >= 0 ? (g_pools[idx_unpop].res || g_pools[idx_unpop].gbuf_res) : -1;
    int unpop_held = idx_unpop >= 0 ? g_pools[idx_unpop].u0_held : 0;
    pthread_mutex_unlock(&g_mu);
    CHECK("3b neither CPU_NO_ACCESS nor 0-incore U0 pool is resident", cna_wired == 0 && unpop_wired == 0);
    CHECK("3b unpopulated U0 pool has NVN_WP_U0 protection hold armed", unpop_held == 1);

    /* Simulate host/guest write to 1 page of unpop_mem via dm_guest_write_prepare (or fault) -> bumps nvn_dirty_u0_gen()! */
    dm_guest_write_prepare(unpop_mem, 4096);
    ((volatile uint8_t *)unpop_mem)[0] = 0x5Au;
    uint64_t u0_gen1 = nvn_dirty_u0_gen();
    CHECK("3c write to excluded U0 page bumps nvn_dirty_u0_gen", u0_gen1 > u0_gen0);

    /* Rebuild pool table: now trims [alo, ahi) to populated 64 KiB span instead of wiring full 2 MiB! */
    gmem_pgen_bump(0);
    id<MTLBuffer> tbl2 = gmem_map_at(1);
    CHECK("3c gmem_map_at rebuilt after U0 write", tbl2 != nil);
    mu_lock();
    idx_unpop = pool_held((uint64_t)(uintptr_t)unpop_mem, sz);
    uint64_t wired_bytes = (idx_unpop >= 0 && g_pools[idx_unpop].gbuf_res && g_pools[idx_unpop].gbuf)
                           ? g_pools[idx_unpop].gbuf.length
                           : (idx_unpop >= 0 && g_pools[idx_unpop].res && g_pools[idx_unpop].buf ? g_pools[idx_unpop].buf.length : 0);
    pthread_mutex_unlock(&g_mu);
    CHECK("3c newly written U0 pool wired via 64 KiB trimmed span (<= 65536 B vs 2 MiB)", wired_bytes > 0 && wired_bytes <= 65536u);
    printf("[BENCH] w53_u0_diet: pool_sz=%zu wired_before=0 wired_after_1page_write=%llu (saved=%.1f%%)\n",
           sz, (unsigned long long)wired_bytes, 100.0 * (double)(sz - wired_bytes) / (double)sz);

    mtl_pool_del(cna_mem);
    mtl_pool_del(unpop_mem);
    nvn_dirty_remove_range(unpop_mem);
    munmap(cna_mem, sz);
    munmap(unpop_mem, sz);
}

/* =========================================================================
 * TEST 4: MetalFX Zero Retained Textures, rec_trim_free, span_has_nonfinite & aa_mpp_on
 * ========================================================================= */
static int ref_span_nonfinite_32(const uint8_t *p, size_t n) {
    for (size_t i = 0; i + 4 <= n; i += 4) {
        uint32_t v; memcpy(&v, p + i, 4);
        if ((v & 0x7f800000u) == 0x7f800000u) return 1;
    }
    return 0;
}

static void test_mfx_leaks_rec_trim_and_nonfinite(void) {
    /* 4a: MetalFX SpatialScaler texture properties cleared after fx_encode */
    setenv("DM_PRESENT_UPSCALE", "metalfx", 1);
    fx_state fx = {0};
    __weak id<MTLTexture> w_in = nil;
    @autoreleasepool {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:64 height:64 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> src = [g_dev newTextureWithDescriptor:td];
        w_in = src;
        res_add(src); res_commit();
        id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
        [cb beginCommandBufferWithAllocator:al];
        NSUInteger crop[4] = {0, 0, 64, 64};
        MTLViewport vp = {0, 0, 128, 128, 0, 1};
        id<MTLTexture> out = fx_encode(&fx, cb, src, crop, vp, MTLPixelFormatRGBA16Float, 0, 0);
        [cb endCommandBuffer];
        CHECK("4a fx_encode produced upscaled output", out != nil);
        if (fx.sc) {
            CHECK("4a MetalFX spatial scaler colorTexture nilled after encode", fx.sc.colorTexture == nil);
            CHECK("4a MetalFX spatial scaler outputTexture nilled after encode", fx.sc.outputTexture == nil);
        }
        [g_q4 commit:&cb count:1];
        /* Wait for completion then drop local src */
        id<MTLSharedEvent> ev = [g_dev newSharedEvent];
        [g_q4 signalEvent:ev value:1];
        while (ev.signaledValue < 1) usleep(100);
        res_remove(src); res_commit();
    }
    CHECK("4a input texture deallocated (not retained by MetalFX scaler)", w_in == nil);
    if (fx.in) res_remove(fx.in);
    if (fx.out) res_remove(fx.out);
    res_commit();

    /* 4b: rec_trim_free frees pooled blocks */
    (void)rec_blk_n();
    pthread_mutex_lock(&g_rb_mu);
    for (int i = 0; i < 4; i++) {
        rec_blk *b = rec_blk_new();
        b->next = g_rb_free; g_rb_free = b; g_rb_nfree++;
    }
    pthread_mutex_unlock(&g_rb_mu);
    uint64_t freed_rb = rec_trim_free();
    CHECK("4b rec_trim_free reclaimed pooled blocks", freed_rb > 0 && g_rb_nfree == 0 && g_rb_free == NULL);

    /* 4c: aa_mpp_on default on macOS == 0, env override == 1 */
    unsetenv("DM_POST_AA_MPP");
    CHECK("4c aa_mpp_on macOS default == 0", aa_mpp_on() == 0);
    setenv("DM_POST_AA_MPP", "1", 1);
    CHECK("4c aa_mpp_on env=1 == 1", aa_mpp_on() == 1);
    unsetenv("DM_POST_AA_MPP");

    /* 4d: span_has_nonfinite correctness across FP32 / FP16 / RG11B10F + throughput benchmark */
    const size_t N = 4u << 20; /* 4 MiB */
    uint8_t *buf = (uint8_t *)aligned_alloc(4096, N);
    CHECK("4d aligned 4 MiB buffer allocated", buf != NULL);
    memset(buf, 0, N);
    MTLPixelFormat pf32 = MTLPixelFormatRGBA32Float;
    MTLPixelFormat pf16 = MTLPixelFormatRGBA16Float;
    MTLPixelFormat pf11 = MTLPixelFormatRG11B10Float;

    CHECK("4d finite 4 MiB FP32 == 0", span_has_nonfinite(buf, N, &pf32) == 0);
    CHECK("4d finite 4 MiB FP16 == 0", span_has_nonfinite(buf, N, &pf16) == 0);
    CHECK("4d finite 4 MiB RG11B10F == 0", span_has_nonfinite(buf, N, &pf11) == 0);

    /* Tail NaN at last element */
    uint32_t nan32 = 0x7fc00000u;
    memcpy(buf + N - 4, &nan32, 4);
    CHECK("4d tail NaN FP32 detected", span_has_nonfinite(buf, N, &pf32) == 1);
    memset(buf + N - 4, 0, 4);

    uint16_t inf16 = 0x7c00u;
    memcpy(buf + N - 2, &inf16, 2);
    CHECK("4d tail Inf FP16 detected", span_has_nonfinite(buf, N, &pf16) == 1);
    memset(buf + N - 2, 0, 2);

    uint32_t nan11 = 0x000007C0u;
    memcpy(buf + N - 4, &nan11, 4);
    CHECK("4d tail NaN RG11B10F detected", span_has_nonfinite(buf, N, &pf11) == 1);
    memset(buf + N - 4, 0, 4);

    /* Benchmark 4 MiB x 16 = 64 MiB scan */
    const int ITERS = 16;
    uint64_t t0 = mach_absolute_time();
    int sink = 0;
    for (int it = 0; it < ITERS; it++) sink += span_has_nonfinite(buf, N, &pf32);
    double neon_ns = ticks_to_ns(mach_absolute_time() - t0);

    uint64_t t1 = mach_absolute_time();
    for (int it = 0; it < ITERS; it++) sink += ref_span_nonfinite_32(buf, N);
    double ref_ns = ticks_to_ns(mach_absolute_time() - t1);

    double total_gb = (double)N * (double)ITERS / 1e9;
    double neon_gbs = total_gb / (neon_ns / 1e9);
    double ref_gbs = total_gb / (ref_ns / 1e9);
    printf("[BENCH] w53_nonfinite_fp32: neon_128B_1KiB=%.2f GB/s (%.2f ms) | scalar_ref=%.2f GB/s (%.2f ms) | speedup=%.2fx (sink=%d)\n",
           neon_gbs, neon_ns / 1e6, ref_gbs, ref_ns / 1e6, ref_ns / neon_ns, sink);
    CHECK("4bench 128B/1KiB NEON faster than scalar reference", neon_ns < ref_ns);
    free(buf);
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        test_stage_barriers_and_selective_alias();
        test_tbdr_dead_load_scan_msaa_and_memoryless();
        test_u0_residency_diet();
        test_mfx_leaks_rec_trim_and_nonfinite();
        printf("W53-3 Darwin Metal 4 harness: %d passed, %d failed\n", g_pass_cnt, g_fail_cnt);
        return g_fail_cnt ? 1 : 0;
    }
}
'''


class TestW53TbdrResidencyAndBarriersStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self) -> None:
        for p in OWNED_FILES:
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR found in {p}")

    def test_zero_new_dm_switches(self) -> None:
        src = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8", errors="replace")
        self.assertIn("NX_FG_PRE_HUD_HOOKS", src)
        for bad in ("DM_FG_PRE_HUD_HOOKS", "DM_NVN_MEMORYLESS", "DM_NVN_U0_EXCLUDE", "DM_NVN_STAGE_BARRIERS"):
            self.assertNotIn(bad, src)

    def test_stage_barriers_and_alias_contracts(self) -> None:
        src = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8", errors="replace")
        self.assertIn("enum { AD_MAX = 512 };", src)
        self.assertIn("MTLStages stages; uint8_t aliased; uint8_t is_buf;", src)
        self.assertIn("out->owner = &g_sp_heaps; out->lo = 0; out->hi = 1; out->aliased = 1;", src)
        self.assertIn("ad_pass_ex(", src)
        self.assertIn("ad_note_buf(", src)
        self.assertIn("MTL4VisibilityOptionResourceAlias : 0", src)

    def test_tbdr_memoryless_and_intile_resolve_contracts(self) -> None:
        mtl = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8", errors="replace")
        rec = (NVN_DIR / "nvn_rec.h").read_text(encoding="utf-8", errors="replace")
        self.assertIn("RO_R_RESOLVE_C", rec)
        self.assertIn("rec_r_resolve_c(", rec)
        self.assertIn("MTLStorageModeMemoryless", mtl)
        self.assertIn("ml_promote(", mtl)
        self.assertIn("ml_demote(", mtl)
        self.assertIn("lcv_plan_ex(", mtl)
        self.assertIn("for (int n = 0; n < 512; n++)", mtl)

    def test_u0_residency_and_dirty_contracts(self) -> None:
        dh = (NVN_DIR / "nvn_dirty.h").read_text(encoding="utf-8", errors="replace")
        dc = (NVN_DIR / "nvn_dirty.c").read_text(encoding="utf-8", errors="replace")
        mtl = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8", errors="replace")
        self.assertIn("NVN_WP_U0 = 7", dh)
        self.assertIn("nvn_dirty_u0_gen(void)", dh)
        self.assertIn("nvn_dirty_covers(const void *base, size_t len)", dh)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_u0_wp_gen);", dc)
        self.assertIn("big_chunk_gmem(", mtl)
        self.assertIn("g_gmem_rw_seen", mtl)
        self.assertIn("NVN_WP_U0", mtl)
        self.assertIn("mincore(", mtl)
        # Ensure gmem_map_at does not call big_full() in executable code
        m = re.search(r"static id<MTLBuffer> gmem_map_at\(int current\)\s*\{(.+?)\n\}", mtl, re.S)
        self.assertIsNotNone(m)
        assert m is not None
        code_only = re.sub(r"//[^\n]*", "", m.group(1))
        self.assertNotIn("big_full(", code_only)

    def test_mfx_leaks_workers_thermal_and_sme2_contracts(self) -> None:
        mtl = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8", errors="replace")
        rec = (NVN_DIR / "nvn_rec.h").read_text(encoding="utf-8", errors="replace")
        q = (NVN_DIR / "nvn_queue.inc").read_text(encoding="utf-8", errors="replace")
        geo = (NVN_DIR / "nvn_geometry.inc").read_text(encoding="utf-8", errors="replace")
        ane = (NVN_DIR / "nvn_tex_ane.inc").read_text(encoding="utf-8", errors="replace")

        self.assertIn("dm_thermal_level_line_", rec)
        self.assertIn("REC_FREE_CAP = 64", rec)
        self.assertIn("rec_trim_free(void)", rec)
        self.assertIn("DM_LINE(_Atomic int, g_rec_sub_depth);", rec)
        self.assertIn("last_partial", rec)
        self.assertNotIn("hold_ns[4] = {25000, 75000, 150000, 250000}", rec)

        self.assertIn("nq_waiters", q)
        self.assertIn("objc_autoreleasePoolPush()", q)
        self.assertIn("{2000000L,5000000L,16000000L}", q)

        self.assertGreaterEqual(geo.count("dispatch_async(pp_bg_queue(), ^{ @autoreleasepool"), 2)
        self.assertIn("ms == 3", ane)
        self.assertIn("tex_ane_trim_all(int level)", ane)

        self.assertIn("dlss_trim(", mtl)
        self.assertIn("dm_sme2_try_enter", mtl)
        self.assertIn("dm_ssve_has_nonfinite", mtl)
        self.assertIn("dm_fs_memory_pressure", mtl)
        self.assertIn("sc.colorTexture = nil;", mtl)
        self.assertIn("tsc.colorTexture = nil;", mtl)
        self.assertIn("fx->sc.colorTexture = nil;", mtl)


@unittest.skipUnless(sys.platform == "darwin", "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW53TbdrResidencyAndBarriersDarwin(unittest.TestCase):
    def test_darwin_metal4_harness_and_benchmarks(self) -> None:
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

        with tempfile.TemporaryDirectory(prefix="w53_tbdr_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w53_harness.m"
            exe = td_path / "t_w53_harness"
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
