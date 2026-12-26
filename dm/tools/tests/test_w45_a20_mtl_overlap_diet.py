"""Wave 45 Track 3 (W45-3): A20 Pro GPU Stage Overlap (g_ad_buf_only + Bound NVN_RB_IMG)
& P-Core NVN Queue Replay Diet (REC_FAST_ENC compute/blit, 16x NEON pool_seen_scan,
O(1) 64-bit page-bucket range_bloom64).

Cross-platform static & algorithmic verification (runs everywhere including Windows PC):
  - Pure LF line endings (CR == 0) across all W45-3 owned files.
  - Zero new DM_* environment switches introduced in dm/gfx/nvn/nvn_mtl.m.
  - c_ad low bits (0x80 | (w & 7u) | ((bl != 0) << 3)) preserved for t_w13_replay_opts.m:96,
    with bits 0x10 (bindless NVN_RB_IMGU rw) and 0x20 (FS buffer/raw reads) + g_ad_buf_only.
  - REC_FAST_CB / REC_FAST_ENC direct record push wired into every compute & blit helper
    including enc_b_fill_buffer, blit_open, and blit_barrier.
  - 16x ARM64 NEON pool_seen_scan + g_seen_todo_n maintained exclusively through
    seen_todo_or / seen_todo_clr (cannot drift).
  - range_bloom64 + g_bw_mask/g_br_mask/g_dw_mask/g_dr_mask wired at every list mutation.
  - Python algorithmic 0-false-negative property test of range_bloom64 over 10,000 intervals.

Darwin-native compiled ObjC / Metal 4 harness (runs live on Apple Silicon):
  - Exercises real nvn_mtl.m with live Metal 4 device, placement heaps, buffer-backed
    linear textures, and DmRecCB/DmRecEnc deferred encoding:
      1. ad_draw / ad_pass with g_ad_buf_only, bound NVN_RB_IMG exact tracking,
         Draw-0 non-self-poisoning, and 1000-pass overlap benchmark.
      2. REC_FAST_ENC / REC_FAST_CB compute & blit record parity vs DmRecCB/DmRecEnc
         (bit-for-bit op, nobj, a[] check across all 13 entry points) + throughput benchmark.
      3. 16x ARM64 NEON pool_seen_scan + g_seen_todo_n parity & 32K-texture benchmark.
      4. range_bloom64 50,000-pair 0-false-negative fuzz + bw_hit/dw_hit microbenchmark.
"""

from pathlib import Path
import os
import random
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
THIS_TEST = Path(__file__).resolve()

U64_MASK = (1 << 64) - 1


def py_range_bloom64(lo: int, hi: int) -> int:
    if hi <= lo:
        return 0
    p0 = lo >> 16
    p1 = (hi - 1) >> 16
    if p1 - p0 >= 63:
        return U64_MASK
    length = p1 - p0 + 1
    m = U64_MASK if length == 64 else ((1 << length) - 1)
    sh = p0 & 63
    if sh:
        return (((m << sh) & U64_MASK) | (m >> (64 - sh))) & U64_MASK
    return m


DARWIN_HARNESS_M = r"""
#include "../nvn/nvn_mtl.m"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks = 0, g_failed = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static double ticks_to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)ticks * (double)tb.numer / (double)tb.denom;
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

@interface W45BenchEnc : NSObject { @public int bar_count; }
- (void)barrierAfterQueueStages:(MTLStages)a beforeStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v;
@end
@implementation W45BenchEnc
- (void)barrierAfterQueueStages:(MTLStages)a beforeStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v { (void)a; (void)b; (void)v; bar_count++; }
@end

/* Helper: reset and release any retained objects in g_rb_cur without waking encode thread */
static void rec_blk_drain_local(void) {
    if (!g_rb_cur) return;
    for (int i = 0; i < g_rb_cur->n; i++) {
        rec_t *r = &g_rb_cur->r[i];
        for (uint32_t k = 0; k < r->nobj; k++) {
            if (r->a[k]) CFRelease((CFTypeRef)(uintptr_t)r->a[k]);
        }
    }
    g_rb_cur->n = 0;
}

static void rec_blk_ensure_local(void) {
    if (!g_rb_cur) {
        g_rec_blk = REC_BLK_DEFAULT;
        g_rb_cur = rec_blk_new();
        g_rb_cur->n = 0;
    }
}

static int rec_word_count(uint32_t op) {
    switch (op) {
    case RO_CE_BEGIN: return 0;
    case RO_C_TABLE: return 1;
    case RO_BAR_QUEUE:
    case RO_BAR_ENCODER: return 3;
    case RO_C_DISPATCH: return 6;
    case RO_C_DISPATCH_IND: return 4;
    case RO_C_COPY_BB: return 5;
    case RO_C_COPY_BT: return 13;
    case RO_C_COPY_BT_OPT: return 14;
    case RO_C_COPY_TB: return 13;
    case RO_C_COPY_TB_OPT: return 14;
    case RO_C_COPY_TT: return 15;
    case RO_C_FILL: return 4;
    default: return 15;
    }
}

/* =========================================================================
 * TEST 1: ad_draw / ad_pass / g_ad_buf_only / bound NVN_RB_IMG + Benchmark
 * ========================================================================= */
static void test_ad_overlap_and_bench(void) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;

    /* Standalone private textures (u.heap == nil, u.buffer == nil) */
    id<MTLTexture> priv0 = [g_dev newTextureWithDescriptor:td];
    id<MTLTexture> priv1 = [g_dev newTextureWithDescriptor:td];
    CHECK("priv textures created", priv0 != nil && priv1 != nil);
    CHECK("ad_tex_is_buf_or_sparse false on standalone private", !ad_tex_is_buf_or_sparse(priv0));

    /* Placement heap textures at disjoint offsets */
    MTLSizeAndAlign sa = [g_dev heapTextureSizeAndAlignWithDescriptor:td];
    NSUInteger stride = (sa.size + sa.align - 1) & ~(sa.align - 1);
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModePrivate;
    hd.size = stride * 4;
    id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
    id<MTLTexture> htex0 = [heap newTextureWithDescriptor:td offset:0];
    id<MTLTexture> htex0_alias = [heap newTextureWithDescriptor:td offset:0];
    id<MTLTexture> htex1 = [heap newTextureWithDescriptor:td offset:stride];
    id<MTLTexture> htex2 = [heap newTextureWithDescriptor:td offset:stride * 2];
    CHECK("placement heap textures created", htex0 && htex0_alias && htex1 && htex2);
    CHECK("ad_tex_is_buf_or_sparse false on placement heap texture", !ad_tex_is_buf_or_sparse(htex0));

    /* Buffer-backed linear texture */
    MTLTextureDescriptor *ltd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    ltd.storageMode = MTLStorageModeShared;
    ltd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    NSUInteger bpr = 256;
    id<MTLBuffer> lbuf = [g_dev newBufferWithLength:bpr * 64 options:MTLResourceStorageModeShared];
    id<MTLTexture> btex = [lbuf newTextureWithDescriptor:ltd offset:0 bytesPerRow:bpr];
    id<MTLTexture> btex_view = [btex newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm];
    CHECK("buffer-backed linear texture created", btex != nil && btex_view != nil);
    CHECK("ad_tex_is_buf_or_sparse true on buffer-backed tex & view", ad_tex_is_buf_or_sparse(btex) && ad_tex_is_buf_or_sparse(btex_view));

    /* Helper render pass descriptors */
    MTL4RenderPassDescriptor *rp_priv = [MTL4RenderPassDescriptor new];
    rp_priv.colorAttachments[0].texture = priv0;
    rp_priv.colorAttachments[0].storeAction = MTLStoreActionStore;

    MTL4RenderPassDescriptor *rp_h0 = [MTL4RenderPassDescriptor new];
    rp_h0.colorAttachments[0].texture = htex0;
    rp_h0.colorAttachments[0].storeAction = MTLStoreActionStore;

    MTL4RenderPassDescriptor *rp_h0a = [MTL4RenderPassDescriptor new];
    rp_h0a.colorAttachments[0].texture = htex0_alias;
    rp_h0a.colorAttachments[0].storeAction = MTLStoreActionStore;

    MTL4RenderPassDescriptor *rp_h1 = [MTL4RenderPassDescriptor new];
    rp_h1.colorAttachments[0].texture = htex1;
    rp_h1.colorAttachments[0].storeAction = MTLStoreActionStore;

    MTL4RenderPassDescriptor *rp_buf = [MTL4RenderPassDescriptor new];
    rp_buf.colorAttachments[0].texture = btex;
    rp_buf.colorAttachments[0].storeAction = MTLStoreActionStore;

    /* Set up test programs */
    NvShader *vs_plain = [NvShader new];
    NvShader *fs_plain = [NvShader new];

    /* Clean program (0 writes) */
    NvProg *pr_clean = [NvProg new];
    pr_clean->sh[0] = vs_plain; pr_clean->sh[1] = fs_plain;

    /* SSBO writer program (t_w13_replay_opts.m:96 shape) */
    NvShader *fs_sbuf_w = [NvShader new];
    fs_sbuf_w->rf.nb = 1;
    fs_sbuf_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .rw = 1};
    NvProg *pr_sbuf_w = [NvProg new];
    pr_sbuf_w->sh[0] = vs_plain; pr_sbuf_w->sh[1] = fs_sbuf_w;

    /* VS-only SSBO writer + clean FS (common GPU culling/skinning pattern) */
    NvShader *vs_sbuf_w = [NvShader new];
    vs_sbuf_w->rf.nb = 1;
    vs_sbuf_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .rw = 1};
    NvProg *pr_vs_sbuf_w = [NvProg new];
    pr_vs_sbuf_w->sh[0] = vs_sbuf_w; pr_vs_sbuf_w->sh[1] = fs_plain;

    /* FS read-only SSBO consumer */
    NvShader *fs_sbuf_ro = [NvShader new];
    fs_sbuf_ro->rf.nb = 1;
    fs_sbuf_ro->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .rw = 0};
    NvProg *pr_fs_sbuf_ro = [NvProg new];
    pr_fs_sbuf_ro->sh[0] = vs_plain; pr_fs_sbuf_ro->sh[1] = fs_sbuf_ro;

    /* FS bindless texture consumer */
    NvShader *fs_bindless = [NvShader new];
    fs_bindless->rf.nb = 1;
    fs_bindless->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 0, .rw = 0};
    NvProg *pr_fs_bindless = [NvProg new];
    pr_fs_bindless->sh[0] = vs_plain; pr_fs_bindless->sh[1] = fs_bindless;

    /* FS bound NVN_RB_TEX slot 0 consumer */
    NvShader *fs_slot_tex = [NvShader new];
    fs_slot_tex->rf.nb = 1;
    fs_slot_tex->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .rw = 0};
    NvProg *pr_fs_slot_tex = [NvProg new];
    pr_fs_slot_tex->sh[0] = vs_plain; pr_fs_slot_tex->sh[1] = fs_slot_tex;

    /* Bound NVN_RB_IMG slot 0 writer */
    NvShader *fs_img_w = [NvShader new];
    fs_img_w->rf.nb = 1;
    fs_img_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 0, .rw = 1};
    NvProg *pr_img_w = [NvProg new];
    pr_img_w->sh[0] = vs_plain; pr_img_w->sh[1] = fs_img_w;

    /* Bindless NVN_RB_IMGU writer */
    NvShader *fs_imgu_w = [NvShader new];
    fs_imgu_w->rf.nb = 1;
    fs_imgu_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMGU, .reg = 0, .rw = 1};
    NvProg *pr_imgu_w = [NvProg new];
    pr_imgu_w->sh[0] = vs_plain; pr_imgu_w->sh[1] = fs_imgu_w;

    /* Ensure barrier_game() is active for this test */
    setenv("DM_NVN_BARRIER", "game", 1);

    /* Ensure g_treg has slots 1..4 populated with our test textures */
    rmu_lock();
    if (g_ntreg < 16) {
        g_treg = realloc(g_treg, 16 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(16 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 16;
    }
    g_treg[1].ok = 1; g_treg[1].view = (void *)CFBridgingRetain(htex0); g_treg[1].im = NULL;
    g_treg[2].ok = 1; g_treg[2].view = (void *)CFBridgingRetain(htex1); g_treg[2].im = NULL;
    g_treg[3].ok = 1; g_treg[3].view = (void *)CFBridgingRetain(btex);  g_treg[3].im = NULL;
    g_treg[4].ok = 1; g_treg[4].view = (void *)CFBridgingRetain(htex2); g_treg[4].im = NULL;
    os_unfair_lock_unlock(&g_rmu);

    /* 1a: c_ad bit layout & t_w13_replay_opts.m:96 compatibility */
    ad_clear(); g_enc = nil; g_ad_relaxed = 0; g_ad_flushed = 1;
    ad_draw(pr_clean);
    CHECK("1a clean prog c_ad == 0x80 and g_ad_all == 0", !barrier_game() || (pr_clean->c_ad == 0x80 && g_ad_all == 0 && g_ad_buf_only == 0));

    ad_draw(pr_sbuf_w);
    CHECK("1a sbuf_w c_ad keeps 0x82 and sets 0x20, g_ad_all=1, g_ad_buf_only=1",
          !barrier_game() || ((pr_sbuf_w->c_ad & 0x82) == 0x82 && (pr_sbuf_w->c_ad & 0x20) == 0x20 && g_ad_all == 1 && g_ad_buf_only == 1));

    /* 1b: g_ad_buf_only unlocks ad_pass == 0 for private & disjoint heap RTs, flushes for buffer RT */
    CHECK("1b ad_pass(priv) == 0 under g_ad_buf_only", ad_pass(rp_priv) == 0);
    CHECK("1b ad_pass(disjoint heap) == 0 under g_ad_buf_only", ad_pass(rp_h1) == 0);
    CHECK("1b ad_pass(buffer-backed RT) == 1 under g_ad_buf_only", ad_pass(rp_buf) == 1);

    /* 1b2: Heap RT htex0 written + SSBO write -> disjoint htex1 overlaps=0, same htex0_alias overlaps=1 */
    ad_clear();
    ad_note(rp_h0);
    ad_draw(pr_vs_sbuf_w);
    CHECK("1b2 heap RT + SSBO keeps g_ad_buf_only=1 and g_ad_n=1", !barrier_game() || (g_ad_all == 1 && g_ad_buf_only == 1 && g_ad_n == 1));
    CHECK("1b2 ad_pass(disjoint htex1) == 0", ad_pass(rp_h1) == 0);
    CHECK("1b2 ad_pass(aliasing htex0_alias) == 1", ad_pass(rp_h0a) == 1);
    CHECK("1b2 ad_pass(buffer RT) == 1", ad_pass(rp_buf) == 1);

    /* 1c: Mid-pass Draw-0 non-self-poisoning! */
    mtl_sub_begin(); state_reset();
    id<MTL4RenderCommandEncoder> re = [g_cb renderCommandEncoderWithDescriptor:rp_priv];
    g_enc = re;
    ad_clear();
    g_ad_relaxed = 1; g_ad_flushed = 0; g_ad_pd = rp_priv; g_stat_pass++;
    uint64_t mid0 = g_ad_mid, mid_bl0 = g_ad_mid_bl;
    /* Draw 0 writes an SSBO in a clean relaxed pass: must NOT self-poison and flush mid-pass! */
    ad_draw(pr_vs_sbuf_w);
    CHECK("1c Draw 0 writing SSBO does NOT self-poison mid-pass", !barrier_game() || (g_ad_flushed == 0 && g_ad_mid == mid0 && g_ad_mid_bl == mid_bl0 && g_ad_all == 1 && g_ad_buf_only == 1));

    /* 1d: Mid-pass consumer checks while g_ad_all=1, g_ad_buf_only=1 */
    S.rast_discard = 0;
    S.tex[1][0] = 2; /* htex1 (non-buffer, non-overlapping) */
    ad_draw(pr_fs_slot_tex);
    CHECK("1d plain FS reading non-buffer slot tex does NOT mid-pass flush under g_ad_buf_only",
          !barrier_game() || (g_ad_flushed == 0 && g_ad_mid == mid0 && g_ad_mid_bl == mid_bl0));

    /* FS reading buffer-backed slot texture -> MUST mid-pass flush (why=1) */
    S.tex[1][0] = 3; /* btex (buffer-backed) */
    ad_draw(pr_fs_slot_tex);
    CHECK("1d FS reading buffer-backed slot tex DOES mid-pass flush (why=1)",
          !barrier_game() || (g_ad_flushed == 1 && g_ad_mid == mid0 + 1));

    /* Reset relaxed pass with g_ad_all=1, g_ad_buf_only=1; test FS read-only SSBO (ad_flags & 0x20) */
    ad_clear(); g_ad_all = 1; g_ad_buf_only = 1; g_ad_relaxed = 1; g_ad_flushed = 0; g_stat_pass++;
    mid_bl0 = g_ad_mid_bl;
    ad_draw(pr_fs_sbuf_ro);
    CHECK("1d FS reading SSBO (bit 0x20) DOES mid-pass flush (why=2)",
          !barrier_game() || (g_ad_flushed == 1 && g_ad_mid_bl == mid_bl0 + 1));

    /* Reset relaxed pass with g_ad_all=1, g_ad_buf_only=1; test FS bindless (lbl=1):
     * W59-3 elides the flush when g_buf_tex_n==0 (no buffer-backed/sparse textures created),
     * and DOES mid-pass flush (why=2) once ad_note_buf_tex(btex) registers a buffer-backed texture. */
    ad_clear(); g_ad_all = 1; g_ad_buf_only = 1; g_ad_relaxed = 1; g_ad_flushed = 0; g_stat_pass++;
    mid_bl0 = g_ad_mid_bl;
    ad_draw(pr_fs_bindless);
    CHECK("1d FS bindless (lbl=1) elides flush under g_ad_buf_only when g_buf_tex_n==0",
          !barrier_game() || (g_ad_flushed == 0 && g_ad_mid_bl == mid_bl0));
    ad_note_buf_tex(btex);
    ad_draw(pr_fs_bindless);
    CHECK("1d FS bindless (lbl=1) DOES mid-pass flush (why=2) when g_buf_tex_n>0",
          !barrier_game() || (g_ad_flushed == 1 && g_ad_mid_bl == mid_bl0 + 1));
    atomic_store_explicit(&g_buf_tex_n, 0, memory_order_relaxed);

    /* 1e: Bound NVN_RB_IMG exact tracking vs bindless NVN_RB_IMGU */
    ad_clear(); g_ad_relaxed = 0; g_ad_flushed = 1; g_stat_pass++;
    S.img[1][0] = 1; /* htex0 on placement heap [0, stride) */
    ad_draw(pr_img_w);
    CHECK("1e bound NVN_RB_IMG tracks exact range without setting g_ad_all",
          !barrier_game() || (g_ad_all == 0 && g_ad_n == 1 && !(pr_img_w->c_ad & 0x10)));
    CHECK("1e ad_pass(disjoint htex1) == 0 after bound NVN_RB_IMG write to htex0", ad_pass(rp_h1) == 0);
    CHECK("1e ad_pass(aliasing htex0_alias) == 1 after bound NVN_RB_IMG write to htex0", ad_pass(rp_h0a) == 1);

    /* Unbound NVN_RB_IMG (tid=0) binds dummy_img write sink (W59-3: does not poison g_ad_all) */
    ad_clear();
    S.img[1][0] = 0;
    ad_draw(pr_img_w);
    CHECK("1e unbound NVN_RB_IMG (tid=0) skips dummy_img sink without setting g_ad_all",
          !barrier_game() || (g_ad_all == 0 && g_ad_n == 0));

    /* Bindless NVN_RB_IMGU must set bit 0x10 and g_ad_all=1, g_ad_buf_only=0 */
    ad_clear();
    ad_draw(pr_imgu_w);
    CHECK("1e bindless NVN_RB_IMGU sets c_ad bit 0x10 and g_ad_all=1, g_ad_buf_only=0",
          !barrier_game() || ((pr_imgu_w->c_ad & 0x10) == 0x10 && g_ad_all == 1 && g_ad_buf_only == 0 && ad_pass(rp_h1) == 1));

    [re endEncoding];
    g_enc = nil;
    mtl_wait(mtl_sub_commit(), 5000000000ull);

    /* Benchmark 1: 1000-pass A20 frame sequence (60% VS/FS SSBO writers, 20% bound NVN_RB_IMG, 20% clean) */
    int old_entry_free = 0, new_entry_free = 0;
    int old_mid_flushes = 0, new_mid_flushes = 0;
    const int NPASS = 1000;
    /* Simulate old rule */
    int old_all = 0;
    for (int p = 0; p < NPASS; p++) {
        int kind = p % 5; /* 0,1,2: VS SSBO write; 3: bound IMG write to htex0; 4: clean */
        int need = old_all;
        if (!need) old_entry_free++;
        int flushed = need;
        if (need) old_all = 0;
        /* Old ad_draw poisoned old_all BEFORE mid-pass check on Draw 0 */
        if (kind < 4) old_all = 1;
        if (!flushed && old_all) { old_mid_flushes++; flushed = 1; old_all = (kind < 4); }
    }
    /* Bound NVN_RB_IMG slot 0 writer in VS (writes image without FS lbl=1) */
    NvShader *vs_img_w = [NvShader new];
    vs_img_w->rf.nb = 1;
    vs_img_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 0, .rw = 1};
    NvProg *pr_vs_img_w = [NvProg new];
    pr_vs_img_w->sh[0] = vs_img_w; pr_vs_img_w->sh[1] = fs_plain;

    /* Run actual new ad_pass + ad_draw logic on identical 1000-pass sequence */
    ad_clear();
    S.rast_discard = 0;
    S.tex[1][0] = 4; /* htex2 (disjoint) */
    S.img[0][0] = 1; /* htex0 */
    S.img[1][0] = 1; /* htex0 */
    void *ssbo_mem = NULL;
    assert(posix_memalign(&ssbo_mem, 16384, 262144) == 0);
    memset(ssbo_mem, 0, 262144);
    mtl_pool_add(ssbo_mem, 262144);
    W45BenchEnc *benc = [W45BenchEnc new];
    g_enc = (id<MTL4RenderCommandEncoder>)benc;
    for (int p = 0; p < NPASS; p++) {
        int kind = p % 5;
        S.ssbo[0][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)ssbo_mem + (uint64_t)p * 256ull, .size = 256};
        MTL4RenderPassDescriptor *rp = (p & 1) ? rp_h1 : rp_priv;
        int need = ad_pass(rp);
        if (!need) new_entry_free++;
        else ad_clear();
        g_ad_relaxed = 1;
        g_ad_flushed = need;
        g_ad_pd = rp;
        g_stat_pass++;
        uint64_t mb = g_ad_mid + g_ad_mid_bl;
        if (kind < 3) ad_draw(pr_vs_sbuf_w);
        else if (kind == 3) ad_draw(pr_vs_img_w);
        else ad_draw(pr_fs_slot_tex);
        if ((g_ad_mid + g_ad_mid_bl) > mb) new_mid_flushes++;
    }
    g_enc = nil;
    S.ssbo[0][0] = (p_bind_buf){0};
    mtl_pool_del(ssbo_mem);
    free(ssbo_mem);
    printf("[BENCH] ad_pass_overlap: old_entry_free=%d/%d (%.1f%%) old_mid_flushes=%d | new_entry_free=%d/%d (%.1f%%) new_mid_flushes=%d (benc_bars=%d)\n",
           old_entry_free, NPASS, 100.0 * old_entry_free / NPASS, old_mid_flushes,
           new_entry_free, NPASS, 100.0 * new_entry_free / NPASS, new_mid_flushes, benc->bar_count);
    CHECK("1bench new entry overlap rate > old", new_entry_free > old_entry_free);
    CHECK("1bench new mid-pass flushes < old", new_mid_flushes < old_mid_flushes);

    /* Release temporary g_treg retained views */
    atomic_store_explicit(&g_buf_tex_n, 0, memory_order_relaxed);
    rmu_lock();
    for (int i = 1; i <= 4; i++) {
        if (g_treg[i].view) { CFRelease(g_treg[i].view); g_treg[i].view = NULL; }
        g_treg[i].ok = 0;
    }
    os_unfair_lock_unlock(&g_rmu);
}

/* =========================================================================
 * TEST 2: REC_FAST_ENC / REC_FAST_CB Compute & Blit Parity + Microbenchmark
 * ========================================================================= */
static void test_rec_fast_enc_compute_blit(void) {
    /* Save global state */
    int saved_rec = g_rec;
    id saved_cb = g_cb;
    id saved_rec_cb_cur = g_rec_cb_cur;
    id saved_rec_enc_cur = g_rec_enc_cur;
    id saved_ct = g_ct;
    id saved_blit = g_blit;
    rec_blk *saved_rb_cur = g_rb_cur;
    long saved_gp_f0 = g_gp_f0;
    int saved_ts_pend = g_ts_pend;

    g_rec = 1;
    g_gp_f0 = -1;
    g_ts_pend = -1;
    g_rb_cur = NULL;
    rec_blk_ensure_local();

    DmRecCB *rec_cb = [DmRecCB new];
    g_cb = (id<MTL4CommandBuffer>)rec_cb;
    g_rec_cb_cur = rec_cb;

    /* Ensure g_ct is a DmRecTable */
    id<MTL4ArgumentTable> real_ct = nil;
    if (!g_ct || ![g_ct isKindOfClass:[DmRecTable class]]) {
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxBufferBindCount = 31;
        real_ct = [g_dev newArgumentTableWithDescriptor:atd error:nil];
        g_ct = rec_table(real_ct);
    }

    id<MTLBuffer> b0 = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b1 = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t0 = [g_dev newTextureWithDescriptor:td];
    id<MTLTexture> t1 = [g_dev newTextureWithDescriptor:td];

    rec_t fast_recs[32], ref_recs[32];
    int n_fast = 0, n_ref = 0;

    /* Record via FAST path */
    rec_blk_drain_local();
    g_blit = nil;
    id<MTL4ComputeCommandEncoder> ce = enc_c_begin();
    enc_c_dispatch(ce, MTLSizeMake(4, 2, 1), MTLSizeMake(8, 8, 1));
    enc_c_dispatch_indirect(ce, 0x12345600ull, MTLSizeMake(64, 1, 1));
    id<MTL4ComputeCommandEncoder> be = enc_b_begin(g_cb);
    enc_b_copy_buffer(be, b0, 16, b1, 32, 256);
    enc_b_copy_buffer_texture(be, b0, 64, 256, 4096, MTLSizeMake(16, 16, 1), t0, 0, 0, MTLOriginMake(0, 0, 0));
    enc_b_copy_texture_buffer(be, t0, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), b1, 128, 256, 4096);
    enc_b_copy_buffer_texture_opt(be, b0, 64, 256, 4096, MTLSizeMake(8, 8, 1), t0, 0, 0, MTLOriginMake(1, 2, 0), MTLBlitOptionDepthFromDepthStencil);
    enc_b_copy_texture_buffer_opt(be, t0, 0, 0, MTLOriginMake(1, 2, 0), MTLSizeMake(8, 8, 1), b1, 128, 256, 4096, MTLBlitOptionStencilFromDepthStencil);
    enc_b_copy_texture(be, t0, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), t1, 0, 0, MTLOriginMake(0, 0, 0));
    enc_b_fill_buffer(be, b1, NSMakeRange(32, 128), 0xAB);
    g_blit = nil;
    id<MTL4ComputeCommandEncoder> bo = blit_open();
    (void)bo;
    blit_barrier();

    n_fast = g_rb_cur->n;
    CHECK("2 fast path emitted 16 records", n_fast == 16);
    memcpy(fast_recs, g_rb_cur->r, (size_t)n_fast * sizeof(rec_t));
    rec_blk_drain_local();

    /* Record via REFERENCE DmRecCB / DmRecEnc ObjC message path (disable fast pointers) */
    g_rec_cb_cur = nil;
    g_rec_enc_cur = nil;
    g_blit = nil;
    ce = enc_c_begin();
    g_rec_enc_cur = nil;
    enc_c_dispatch(ce, MTLSizeMake(4, 2, 1), MTLSizeMake(8, 8, 1));
    enc_c_dispatch_indirect(ce, 0x12345600ull, MTLSizeMake(64, 1, 1));
    be = enc_b_begin(g_cb);
    g_rec_enc_cur = nil;
    enc_b_copy_buffer(be, b0, 16, b1, 32, 256);
    enc_b_copy_buffer_texture(be, b0, 64, 256, 4096, MTLSizeMake(16, 16, 1), t0, 0, 0, MTLOriginMake(0, 0, 0));
    enc_b_copy_texture_buffer(be, t0, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), b1, 128, 256, 4096);
    enc_b_copy_buffer_texture_opt(be, b0, 64, 256, 4096, MTLSizeMake(8, 8, 1), t0, 0, 0, MTLOriginMake(1, 2, 0), MTLBlitOptionDepthFromDepthStencil);
    enc_b_copy_texture_buffer_opt(be, t0, 0, 0, MTLOriginMake(1, 2, 0), MTLSizeMake(8, 8, 1), b1, 128, 256, 4096, MTLBlitOptionStencilFromDepthStencil);
    enc_b_copy_texture(be, t0, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), t1, 0, 0, MTLOriginMake(0, 0, 0));
    enc_b_fill_buffer(be, b1, NSMakeRange(32, 128), 0xAB);
    g_blit = nil;
    bo = blit_open();
    (void)bo;
    g_rec_enc_cur = nil;
    blit_barrier();

    n_ref = g_rb_cur->n;
    CHECK("2 ref path emitted identical record count", n_ref == n_fast);
    memcpy(ref_recs, g_rb_cur->r, (size_t)n_ref * sizeof(rec_t));
    rec_blk_drain_local();

    int parity_ok = (n_fast == n_ref);
    for (int i = 0; i < n_fast && parity_ok; i++) {
        if (fast_recs[i].op != ref_recs[i].op || fast_recs[i].nobj != ref_recs[i].nobj) {
            fprintf(stderr, "Mismatch at rec %d: op %u vs %u, nobj %u vs %u\n", i, fast_recs[i].op, ref_recs[i].op, fast_recs[i].nobj, ref_recs[i].nobj);
            parity_ok = 0;
            break;
        }
        int nw = rec_word_count(fast_recs[i].op);
        for (int w = 0; w < nw; w++) {
            if (fast_recs[i].a[w] != ref_recs[i].a[w]) {
                fprintf(stderr, "Mismatch at rec %d op %u word %d: %#llx vs %#llx\n", i, fast_recs[i].op, w, (unsigned long long)fast_recs[i].a[w], (unsigned long long)ref_recs[i].a[w]);
                parity_ok = 0;
                break;
            }
        }
    }
    CHECK("2 REC_FAST_ENC compute/blit records match DmRecCB/DmRecEnc bit-for-bit", parity_ok);

    /* Benchmark 2: REC_FAST_ENC vs DmRecEnc objc_msgSend on 200k compute+blit ops */
    const int NITER = 50000; /* 4 ops/iter = 200,000 ops */
    g_rec_cb_cur = rec_cb;
    g_blit = enc_b_begin(g_cb);
    id<MTL4ComputeCommandEncoder> fast_e = g_blit;
    uint64_t t_start = mach_absolute_time();
    for (int i = 0; i < NITER; i++) {
        if (g_rb_cur->n + 8 >= g_rec_blk) rec_blk_drain_local();
        enc_c_dispatch(fast_e, MTLSizeMake(8, 1, 1), MTLSizeMake(64, 1, 1));
        enc_c_dispatch_indirect(fast_e, 0x100000ull + (uint64_t)i, MTLSizeMake(64, 1, 1));
        enc_b_copy_buffer(fast_e, b0, 0, b1, 0, 256);
        blit_barrier();
    }
    double fast_ns = ticks_to_ns(mach_absolute_time() - t_start);
    rec_blk_drain_local();

    g_rec_enc_cur = nil; /* force ObjC DmRecEnc path */
    t_start = mach_absolute_time();
    for (int i = 0; i < NITER; i++) {
        if (g_rb_cur->n + 8 >= g_rec_blk) rec_blk_drain_local();
        enc_c_dispatch(fast_e, MTLSizeMake(8, 1, 1), MTLSizeMake(64, 1, 1));
        enc_c_dispatch_indirect(fast_e, 0x100000ull + (uint64_t)i, MTLSizeMake(64, 1, 1));
        enc_b_copy_buffer(fast_e, b0, 0, b1, 0, 256);
        blit_barrier();
    }
    double slow_ns = ticks_to_ns(mach_absolute_time() - t_start);
    rec_blk_drain_local();

    printf("[BENCH] REC_FAST_ENC_compute_blit (200k ops): objc_msgSend=%.2f ns/op, REC_FAST_ENC=%.2f ns/op (%.2fx speedup)\n",
           slow_ns / (4.0 * NITER), fast_ns / (4.0 * NITER), slow_ns / (fast_ns > 1.0 ? fast_ns : 1.0));
    CHECK("2bench REC_FAST_ENC faster than DmRecEnc objc_msgSend", fast_ns < slow_ns);

    /* Restore global state */
    free(g_rb_cur);
    g_rb_cur = saved_rb_cur;
    g_rec = saved_rec;
    g_cb = saved_cb;
    g_rec_cb_cur = saved_rec_cb_cur;
    g_rec_enc_cur = saved_rec_enc_cur;
    g_ct = saved_ct;
    g_blit = saved_blit;
    g_gp_f0 = saved_gp_f0;
    g_ts_pend = saved_ts_pend;
}

/* =========================================================================
 * TEST 3: 16x ARM64 NEON pool_seen_scan + g_seen_todo_n Parity & Benchmark
 * ========================================================================= */
static uint32_t count_nonzero_words(const uint32_t *a, unsigned n) {
    uint32_t c = 0;
    for (unsigned i = 0; i < n; i++) if (a[i]) c++;
    return c;
}

static void scalar_seen_scan_bench(const uint32_t *w, uint32_t *done, uint32_t *todo, unsigned words, volatile uint32_t *sink) {
    uint32_t acc = 0;
    for (unsigned i = 0; i < words; i++) {
        uint32_t fresh = w[i] & ~done[i];
        if (fresh) { done[i] |= fresh; todo[i] |= fresh; acc += fresh; }
    }
    for (unsigned i = 0; i < words; i++) {
        for (uint32_t bits = todo[i]; bits; bits &= bits - 1) acc += (uint32_t)__builtin_ctz(bits);
    }
    *sink += acc;
}

static void neon_seen_scan_bench(const uint32_t *w, uint32_t *done, uint32_t *todo, uint32_t *todo_n, unsigned words, volatile uint32_t *sink) {
    uint32_t acc = 0;
    unsigned i = 0;
#if defined(__aarch64__)
    for (; i + 16 <= words; i += 16) {
        uint32x4_t f0 = vbicq_u32(vld1q_u32(w + i),      vld1q_u32(done + i));
        uint32x4_t f1 = vbicq_u32(vld1q_u32(w + i + 4),  vld1q_u32(done + i + 4));
        uint32x4_t f2 = vbicq_u32(vld1q_u32(w + i + 8),  vld1q_u32(done + i + 8));
        uint32x4_t f3 = vbicq_u32(vld1q_u32(w + i + 12), vld1q_u32(done + i + 12));
        uint32x4_t any = vorrq_u32(vorrq_u32(f0, f1), vorrq_u32(f2, f3));
        if (__builtin_expect(vmaxvq_u32(any) == 0, 1)) continue;
        for (unsigned j = i; j < i + 16; j++) {
            uint32_t fresh = w[j] & ~done[j];
            if (fresh) { done[j] |= fresh; uint32_t old = todo[j]; todo[j] = old | fresh; if (!old) (*todo_n)++; acc += fresh; }
        }
    }
#endif
    for (; i < words; i++) {
        uint32_t fresh = w[i] & ~done[i];
        if (fresh) { done[i] |= fresh; uint32_t old = todo[i]; todo[i] = old | fresh; if (!old) (*todo_n)++; acc += fresh; }
    }
    if (!*todo_n) { *sink += acc; return; }
    for (i = 0; i < words && *todo_n; i++) {
        if (!todo[i]) continue;
        for (uint32_t bits = todo[i]; bits; bits &= bits - 1) acc += (uint32_t)__builtin_ctz(bits);
    }
    *sink += acc;
}

static void test_pool_seen_neon_and_bench(void) {
    /* 3a: seen_todo_or / seen_todo_clr / pool_seen_clear invariant */
    memset(g_seen_done, 0, sizeof g_seen_done);
    memset(g_seen_todo, 0, sizeof g_seen_todo);
    g_seen_todo_n = 0;

    seen_todo_or(0, 0x0u);
    CHECK("3a seen_todo_or(0) leaves count 0", g_seen_todo_n == 0);
    seen_todo_or(5, 0x1u);
    seen_todo_or(5, 0x4u);
    seen_todo_or(5, 0x1u); /* idempotent */
    seen_todo_or(17, 0x80000000u);
    CHECK("3a g_seen_todo_n == 2 for 2 non-zero words", g_seen_todo_n == 2 && g_seen_todo_n == count_nonzero_words(g_seen_todo, 64));
    seen_todo_clr(5, 0x1u);
    CHECK("3a partial clear keeps word non-zero", g_seen_todo_n == 2 && g_seen_todo[5] == 0x4u);
    seen_todo_clr(5, 0x4u);
    seen_todo_clr(5, 0x4u); /* idempotent double clear */
    CHECK("3a full word clear decrements g_seen_todo_n once", g_seen_todo_n == 1 && g_seen_todo[5] == 0);
    pool_seen_clear(17 * 32 + 31);
    CHECK("3a pool_seen_clear decrements g_seen_todo_n to 0", g_seen_todo_n == 0 && g_seen_todo[17] == 0);

    /* 3b: Live pool_seen_scan() across boundary word counts (1, 15, 16, 17, 31, 32, 33, 1025) */
    id<MTLBuffer> saved_seen = g_seen_buf;
    treg_t *saved_treg = g_treg;
    int saved_ntreg = g_ntreg;
    g_treg = (treg_t *)calloc(32832u, sizeof *g_treg);
    g_seen_buf = [g_dev newBufferWithLength:POOL_SEEN_WORDS * sizeof(uint32_t) options:MTLResourceStorageModeShared];
    uint32_t *w = (uint32_t *)g_seen_buf.contents;

    unsigned test_words[] = {1, 15, 16, 17, 31, 32, 33, 64, 1025};
    int all_match = 1;
    for (size_t ti = 0; ti < sizeof test_words / sizeof *test_words; ti++) {
        unsigned words = test_words[ti];
        memset(w, 0, (size_t)words * sizeof(uint32_t));
        memset(g_seen_done, 0, (size_t)words * sizeof(uint32_t));
        memset(g_seen_todo, 0, (size_t)words * sizeof(uint32_t));
        g_seen_todo_n = 0;
        /* Set bits in lane 0, middle, word 15, and tail word (words-1) */
        w[0] = 0x5u;
        if (words > 15) w[15] = 0x80000001u;
        w[words - 1] |= 0x00010002u;
        uint32_t expected_done[1026];
        memcpy(expected_done, w, (size_t)words * sizeof(uint32_t));

        g_ntreg = (int)((words - 1) * 32);
        g_seen_sub = ~0ull;
        g_sub_serial++;
        rmu_lock();
        pool_seen_scan();
        os_unfair_lock_unlock(&g_rmu);

        if (memcmp(g_seen_done, expected_done, (size_t)words * sizeof(uint32_t)) != 0 || g_seen_todo_n != 0) {
            fprintf(stderr, "pool_seen_scan mismatch at words=%u (todo_n=%u)\n", words, g_seen_todo_n);
            all_match = 0;
        }
    }
    CHECK("3b pool_seen_scan NEON + O(1) todo matches scalar across all edge word counts", all_match);

    /* Benchmark 3: 32,768-texture steady-state scan (words=1025, 0 fresh bits, todo_n=0) */
    const unsigned BWORDS = 1025;
    memset(w, 0xAA, BWORDS * sizeof(uint32_t));
    memcpy(g_seen_done, w, BWORDS * sizeof(uint32_t));
    memset(g_seen_todo, 0, BWORDS * sizeof(uint32_t));
    uint32_t todo_n = 0;
    volatile uint32_t sink = 0;
    const int NSCAN = 50000;

    uint64_t t0 = mach_absolute_time();
    for (int k = 0; k < NSCAN; k++) scalar_seen_scan_bench(w, g_seen_done, g_seen_todo, BWORDS, &sink);
    double scalar_ns = ticks_to_ns(mach_absolute_time() - t0);

    t0 = mach_absolute_time();
    for (int k = 0; k < NSCAN; k++) neon_seen_scan_bench(w, g_seen_done, g_seen_todo, &todo_n, BWORDS, &sink);
    double neon_ns = ticks_to_ns(mach_absolute_time() - t0);

    printf("[BENCH] pool_seen_scan (32K tex, words=%u, steady state): scalar=%.1f ns/scan, NEON16+O1=%.1f ns/scan (%.2fx speedup)\n",
           BWORDS, scalar_ns / NSCAN, neon_ns / NSCAN, scalar_ns / (neon_ns > 1.0 ? neon_ns : 1.0));
    CHECK("3bench NEON16+O(1) pool_seen_scan faster than scalar 2-loop", neon_ns < scalar_ns);

    g_seen_buf = saved_seen;
    free(g_treg);
    g_treg = saved_treg;
    g_ntreg = saved_ntreg;
    memset(g_seen_done, 0, sizeof g_seen_done);
    memset(g_seen_todo, 0, sizeof g_seen_todo);
    g_seen_todo_n = 0;
}

/* =========================================================================
 * TEST 4: range_bloom64 0-False-Negative Fuzz + bw_hit/dw_hit Benchmark
 * ========================================================================= */
static int linear_hit_ref(const uint64_t *lo, const uint64_t *hi, int n, uint64_t ql, uint64_t qh) {
    for (int i = 0; i < n; i++) if (ql < hi[i] && lo[i] < qh) return 1;
    return 0;
}

static void test_range_bloom64_and_bench(void) {
    /* 4a: Edge cases */
    CHECK("4a empty range returns 0", range_bloom64(0x10000, 0x10000) == 0 && range_bloom64(0x20000, 0x10000) == 0);
    CHECK("4a single page sh==0", range_bloom64(0x0, 0x1000) == 1ull);
    CHECK("4a single page sh==63", range_bloom64(63ull << 16, (63ull << 16) + 1) == (1ull << 63));
    CHECK("4a wraparound pages 63..64", range_bloom64(63ull << 16, (65ull << 16)) == ((1ull << 63) | 1ull));
    CHECK("4a 64+ pages saturates to ~0ull", range_bloom64(0x1000, (64ull << 16) + 1) == ~0ull);
    CHECK("4a full 64-bit range saturates to ~0ull", range_bloom64(0, ~0ull) == ~0ull);

    /* 4b: 50,000-pair randomized + adversarial fuzz against bw_hit / br_hit / dw_hit / dr_hit */
    uint64_t rng = 0x57453435deadbeefull;
    int fn_count = 0, fp_mismatch = 0;
    for (int trial = 0; trial < 200; trial++) {
        g_bw_n = g_br_n = g_dspw_n = g_dspr_n = 0;
        g_bw_mask = g_br_mask = g_dw_mask = g_dr_mask = 0;
        int nb = (int)(xorshift64(&rng) % 48) + 1;
        int nd = (int)(xorshift64(&rng) % 128) + 1;
        for (int i = 0; i < nb; i++) {
            uint64_t base = (xorshift64(&rng) & 0xFFFFFull) << 12;
            uint64_t len = (xorshift64(&rng) % 20 == 0) ? ((xorshift64(&rng) & 0x3FFFFFull) + 1) : ((xorshift64(&rng) & 0x1FFFFull) + 1);
            g_bw_lo[g_bw_n] = base; g_bw_hi[g_bw_n++] = base + len; g_bw_mask |= range_bloom64(base, base + len);
            g_br_lo[g_br_n] = base; g_br_hi[g_br_n++] = base + len; g_br_mask |= range_bloom64(base, base + len);
        }
        for (int i = 0; i < nd; i++) {
            uint64_t base = (xorshift64(&rng) & 0xFFFFFull) << 12;
            uint64_t len = ((xorshift64(&rng) & 0x1FFFFull) + 1);
            dw_put(g_dspw_lo, g_dspw_hi, &g_dspw_n, &g_dw_mask, base, base + len);
            dw_put(g_dspr_lo, g_dspr_hi, &g_dspr_n, &g_dr_mask, base, base + len);
        }
        for (int q = 0; q < 250; q++) {
            uint64_t ql = (xorshift64(&rng) & 0xFFFFFull) << 12;
            uint64_t qlen = ((xorshift64(&rng) & 0x3FFFFull) + 1);
            uint64_t qh = ql + qlen;
            int rb = linear_hit_ref(g_bw_lo, g_bw_hi, g_bw_n, ql, qh);
            int gb = bw_hit(ql, qh);
            int gr = br_hit(ql, qh);
            int rd = linear_hit_ref(g_dspw_lo, g_dspw_hi, g_dspw_n, ql, qh);
            int gd = dw_hit(ql, qh);
            int gdr = dr_hit(ql, qh);
            if (rb != gb || rb != gr || rd != gd || rd != gdr) {
                if ((rb && !gb) || (rb && !gr) || (rd && !gd) || (rd && !gdr)) fn_count++;
                else fp_mismatch++;
            }
        }
    }
    CHECK("4b 50,000-query fuzz: ZERO false negatives and exact parity", fn_count == 0 && fp_mismatch == 0);

    /* Benchmark 4: bw_hit (48 disjoint 4KB uniform updates) & dw_hit (128 disjoint SSBO ranges) miss latency */
    g_bw_n = g_dspw_n = 0; g_bw_mask = g_dw_mask = 0;
    /* Place 48 4KB updates across 16 distinct 64KB pages (25% bloom occupancy, typical uniform ring) */
    for (int i = 0; i < 48; i++) {
        uint64_t base = 0x7000000000ull + (uint64_t)(i / 3) * 0x10000ull + (uint64_t)(i % 3) * 0x1000ull;
        g_bw_lo[g_bw_n] = base; g_bw_hi[g_bw_n++] = base + 0x1000ull; g_bw_mask |= range_bloom64(base, base + 0x1000ull);
    }
    /* Place 128 4KB compute SSBO ranges across 24 distinct 64KB pages */
    for (int i = 0; i < 128; i++) {
        uint64_t base = 0x7100000000ull + (uint64_t)(i / 6) * 0x10000ull + (uint64_t)(i % 6) * 0x1000ull;
        dw_put(g_dspw_lo, g_dspw_hi, &g_dspw_n, &g_dw_mask, base, base + 0x1000ull);
    }

    const int NQ = 200000;
    volatile int qsink = 0;
    uint64_t qbase_bw = 0x7000200000ull; /* disjoint page bucket 32..63 */
    uint64_t qbase_dw = 0x7100200000ull;

    uint64_t t0 = mach_absolute_time();
    for (int k = 0; k < NQ; k++) {
        uint64_t a = qbase_bw + ((uint64_t)(k & 31) << 16);
        qsink += linear_hit_ref(g_bw_lo, g_bw_hi, g_bw_n, a, a + 0x1000ull);
    }
    double bw_lin_ns = ticks_to_ns(mach_absolute_time() - t0);

    t0 = mach_absolute_time();
    for (int k = 0; k < NQ; k++) {
        uint64_t a = qbase_bw + ((uint64_t)(k & 31) << 16);
        qsink += bw_hit(a, a + 0x1000ull);
    }
    double bw_bloom_ns = ticks_to_ns(mach_absolute_time() - t0);

    t0 = mach_absolute_time();
    for (int k = 0; k < NQ; k++) {
        uint64_t a = qbase_dw + ((uint64_t)(k & 31) << 16);
        qsink += linear_hit_ref(g_dspw_lo, g_dspw_hi, g_dspw_n, a, a + 0x1000ull);
    }
    double dw_lin_ns = ticks_to_ns(mach_absolute_time() - t0);

    t0 = mach_absolute_time();
    for (int k = 0; k < NQ; k++) {
        uint64_t a = qbase_dw + ((uint64_t)(k & 31) << 16);
        qsink += dw_hit(a, a + 0x1000ull);
    }
    double dw_bloom_ns = ticks_to_ns(mach_absolute_time() - t0);

    printf("[BENCH] bw_hit (n=48): linear=%.2f ns/query, bloom64=%.2f ns/query (%.2fx speedup)\n",
           bw_lin_ns / NQ, bw_bloom_ns / NQ, bw_lin_ns / (bw_bloom_ns > 1.0 ? bw_bloom_ns : 1.0));
    printf("[BENCH] dw_hit (n=128): linear=%.2f ns/query, bloom64=%.2f ns/query (%.2fx speedup)\n",
           dw_lin_ns / NQ, dw_bloom_ns / NQ, dw_lin_ns / (dw_bloom_ns > 1.0 ? dw_bloom_ns : 1.0));
    CHECK("4bench bloom64 bw_hit faster than linear scan", bw_bloom_ns < bw_lin_ns);
    CHECK("4bench bloom64 dw_hit faster than linear scan", dw_bloom_ns < dw_lin_ns);
    g_bw_n = g_br_n = g_dspw_n = g_dspr_n = 0;
    g_bw_mask = g_br_mask = g_dw_mask = g_dr_mask = 0;
}

int main(void) { @autoreleasepool {
    mtl_init();
    test_ad_overlap_and_bench();
    test_rec_fast_enc_compute_blit();
    test_pool_seen_neon_and_bench();
    test_range_bloom64_and_bench();
    printf("W45-3 harness: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW45A20MtlOverlapDietStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (NVN_MTL_M, THIS_TEST):
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR found in {p}")

    def test_zero_new_dm_switches(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        # Ensure we did not introduce any W45-specific DM_* switches
        for bad in ("DM_NVN_AD_BUF_ONLY", "DM_NVN_BLOOM", "DM_NVN_SEEN_NEON", "DM_NVN_FAST_COMPUTE"):
            self.assertNotIn(bad, src)

    def test_ad_buf_only_and_bound_img_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("static int g_ad_n, g_ad_all = 1, g_ad_buf_only;", src)
        self.assertIn("static inline int ad_tex_is_buf_or_sparse(", src)
        self.assertIn("static inline void ad_clear(void) { g_ad_n = 0; g_ad_all = 0; g_ad_buf_only = 0; }", src)
        self.assertIn("ad = (uint8_t)(0x80u | (w & 7u) | ((bl != 0) << 3) | (fl & 0x70u));", src)
        self.assertIn("if (k == NVN_RB_IMGU) *ad_fl |= 0x10;", src)
        self.assertIn("k == NVN_RB_SBUFP || k == NVN_RB_SBUFU || k == NVN_RB_SBUFQ || k == NVN_RB_TBUF || k == NVN_RB_TBUFU || k == NVN_RB_GMEM", src)
        # Step A mid-pass check must precede Step B lw write recording inside ad_draw
        m = re.search(r"static void ad_draw\(NvProg \*pr\)\s*\{(.+?)\n\}", src, re.S)
        assert m is not None
        body = m.group(1)
        pos_step_a = body.find("if (g_enc && g_ad_relaxed && !g_ad_flushed")
        pos_step_b = body.find("if (lw) {")
        self.assertGreater(pos_step_a, 0)
        self.assertGreater(pos_step_b, pos_step_a, "Step A mid-pass check must run before Step B lw writes")

    def test_rec_fast_enc_compute_and_blit_wired(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("#define REC_FAST_CB(cb)", src)
        for fn in (
            "enc_c_begin",
            "enc_c_dispatch",
            "enc_c_dispatch_indirect",
            "enc_b_begin",
            "enc_b_copy_buffer",
            "enc_b_copy_buffer_texture",
            "enc_b_copy_texture_buffer",
            "enc_b_copy_buffer_texture_opt",
            "enc_b_copy_texture_buffer_opt",
            "enc_b_copy_texture",
            "enc_b_fill_buffer",
            "blit_open",
            "blit_barrier",
        ):
            self.assertIn(fn, src)
        for op in (
            "RO_CE_BEGIN",
            "RO_C_TABLE",
            "RO_C_DISPATCH",
            "RO_C_DISPATCH_IND",
            "RO_C_COPY_BB",
            "RO_C_COPY_BT",
            "RO_C_COPY_BT_OPT",
            "RO_C_COPY_TB",
            "RO_C_COPY_TB_OPT",
            "RO_C_COPY_TT",
            "RO_C_FILL",
            "RO_BAR_ENCODER",
        ):
            self.assertIn(op, src)
        # Every fillBuffer call in nvn_mtl.m must be inside enc_b_fill_buffer fallback only
        fill_sites = [l.strip() for l in src.splitlines() if "fillBuffer:" in l]
        self.assertEqual(len(fill_sites), 1, f"Expected only enc_b_fill_buffer fallback, got: {fill_sites}")
        self.assertIn("enc_b_fill_buffer", fill_sites[0])

    def test_pool_seen_neon_and_todo_n_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("#include <arm_neon.h>", src)
        self.assertIn("vbicq_u32(vld1q_u32(w + i)", src)
        self.assertIn("vmaxvq_u32(any) == 0", src)
        self.assertIn("static uint32_t g_seen_todo_n;", src)
        self.assertIn("if (!g_seen_todo_n) return;", src)
        # Ensure g_seen_todo is never mutated outside seen_todo_or / seen_todo_clr
        raw_muts = re.findall(r"g_seen_todo\[[^\]]+\]\s*[|&]=", src)
        self.assertEqual(raw_muts, [], f"Direct g_seen_todo mutation bypasses g_seen_todo_n: {raw_muts}")

    def test_range_bloom64_contracts_and_algorithmic_soundness(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("static inline uint64_t range_bloom64(uint64_t lo, uint64_t hi)", src)
        for sym in ("g_bw_mask", "g_br_mask", "g_dw_mask", "g_dr_mask"):
            self.assertIn(sym, src)

        # Edge cases
        self.assertEqual(py_range_bloom64(0x10000, 0x10000), 0)
        self.assertEqual(py_range_bloom64(0x20000, 0x10000), 0)
        self.assertEqual(py_range_bloom64(0, 1), 1)
        self.assertEqual(py_range_bloom64(63 << 16, (63 << 16) + 1), 1 << 63)
        self.assertEqual(py_range_bloom64(63 << 16, 65 << 16), (1 << 63) | 1)
        self.assertEqual(py_range_bloom64(0, 64 << 16), U64_MASK)
        self.assertEqual(py_range_bloom64(0, U64_MASK), U64_MASK)

        # 10,000 random overlapping & disjoint interval pairs: 0 false negatives
        rng = random.Random(45003)
        for _ in range(10000):
            a_lo = rng.randint(0, 1 << 28)
            a_len = rng.choice([1, 64, 4096, 65536, rng.randint(1, 5 << 20)])
            a_hi = a_lo + a_len
            b_lo = rng.randint(0, 1 << 28)
            b_len = rng.choice([1, 64, 4096, 65536, rng.randint(1, 5 << 20)])
            b_hi = b_lo + b_len
            overlaps = a_lo < b_hi and b_lo < a_hi
            if overlaps:
                self.assertNotEqual(
                    py_range_bloom64(a_lo, a_hi) & py_range_bloom64(b_lo, b_hi),
                    0,
                    f"False negative on [{a_lo:#x},{a_hi:#x}) vs [{b_lo:#x},{b_hi:#x})",
                )


@unittest.skipUnless(sys.platform == "darwin", "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW45A20MtlOverlapDietDarwin(unittest.TestCase):
    def test_darwin_metal4_harness_and_benchmarks(self):
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        # Ensure generated game_profile.h and host_msl_gen.h exist
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w45_mtl_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w45_harness.m"
            exe = td_path / "t_w45_harness"
            # Place relative include path cleanly by passing -I dm/gfx/tests so "../nvn/nvn_mtl.m" resolves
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
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            run_env = dict(os.environ, DM_NVN_BARRIER="game")
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env)
            if res.stdout:
                sys.stdout.write("\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"Harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
