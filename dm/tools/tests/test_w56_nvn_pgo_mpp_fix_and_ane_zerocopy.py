"""Wave 56 Track 3 (W56-3) verification suite:
  1. CRITICAL iPhone Post-AA MPP SIGSEGV fix & cmaa2_mpp_clear_args elimination.
  2. Bowser Hitch Shield telemetry & non-pressure sweep deferral in nvn_mtl.m.
  3. Top-10 nvn_mtl.m replay CPU PGO diet (tstor_get, pc_lookup/pc_holds, bl_conv_ok/bind_sid/pkind,
     op_next/op_next_ctrl, rmu_lock/tex_slot_h, passdump/g_pd_fast/allocprof_level, gw_put_both,
     pr_addr_id memo + same-arena check, bp_now inline).
  4. t_chain_cut.m PGO spin fix (clock_gettime_nsec_np directly instead of bp_now).
  5. Zero-copy CoreML ANE 1-pointer identity hit + reusable 64 B-aligned bounce buffer (nvn_ane.m),
     duplicate prototype removal (nvn_hyper_gov.m), and persistent 64 B-aligned tile scratch +
     up_shared_alloc staging (nvn_tex_ane.inc).

Cross-platform static & invariant verification runs on Windows, Linux, and macOS.
Darwin arm64 native tests compile & execute real Metal 4 / CoreML ANE harnesses on Apple Silicon.
"""

from pathlib import Path
from typing import Any
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
HOST_TESTS_DIR = HOST_DIR / "tests"
TOOLS_DIR = REPO_ROOT / "dm" / "tools"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_ANE_H = NVN_DIR / "nvn_ane.h"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
NVN_HYPER_GOV_M = NVN_DIR / "nvn_hyper_gov.m"
NVN_TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
T_CHAIN_CUT_M = GFX_TESTS_DIR / "t_chain_cut.m"
T_POST_AA_M = GFX_TESTS_DIR / "t_post_aa.m"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    NVN_MTL_M,
    T_CHAIN_CUT_M,
    NVN_ANE_H,
    NVN_ANE_M,
    NVN_HYPER_GOV_M,
    NVN_TEX_ANE_INC,
    THIS_TEST,
)


POST_AA_MPP_HARNESS_M = r"""
#define nvn_game_fps nvn_game_fps_mtl_default
#include "nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int fail, checks;
#define CHECK(msg, cond) do { checks++; if (!(cond)) { fprintf(stderr, "FAIL: %s\n", msg); fail++; } } while (0)

int main(void) { @autoreleasepool {
    setenv("DM_POST_AA_MPP", "1", 1);
    setenv("DM_POST_AA", "edge", 1);
    mtl_init();
    mtl_present_layer(256, 192);
    g_fx_mode = UP_OFF;
    atomic_store(&g_sharp_mode, 0);
    atomic_store(&g_aa_mode, AA_EDGE);

    // 1. Defensive aa_note guards: nil, Private buffer, short Shared buffer must NEVER crash
    aa_note(nil);
    id<MTLBuffer> priv = [g_dev newBufferWithLength:64 options:MTLResourceStorageModePrivate];
    CHECK("private buffer allocated", priv != nil);
    aa_note(priv);
    id<MTLBuffer> short_sh = [g_dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
    CHECK("short shared buffer allocated", short_sh != nil);
    aa_note(short_sh);

    // 2. Real Metal 4 MPP present (offscreen + live path) under MTL_DEBUG_LAYER=1
    CHECK("aa_pipelines(1) ready", aa_pipelines(1));
    CHECK("aa_mpp_on() == 1 with DM_POST_AA_MPP=1", aa_mpp_on() == 1);

    enum { W = 256, H = 192 };
    uint8_t *px = (uint8_t *)calloc((size_t)W * H * 4u, 1u);
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            uint8_t v = (y < (x / 4) + 32) ? 240u : 24u;
            uint8_t *p = px + 4 * (y * W + x);
            p[0] = v; p[1] = v; p[2] = v; p[3] = 255u;
        }
    }
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:W height:H mipmapped:NO];
    sd.storageMode = MTLStorageModeShared;
    sd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> src = [g_dev newTextureWithDescriptor:sd];
    [src replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:px bytesPerRow:W * 4];
    res_add(src); res_commit();

    MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    od.storageMode = MTLStorageModeShared;
    od.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:od];
    int whole[4] = {0, 0, 0, 0};
    int kind = present_offscreen_wait(src, whole, out);
    CHECK("offscreen MPP present succeeded with PRESENT_AA", (kind & PRESENT_AA) != 0 && kind != PRESENT_FAILED);

    // Verify live aa_encode uses MPP with aa.ctl == nil and CPU-initialized indirect args in uvb[AA_UV+8..11]
    res_add(out); res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    id<MTLSharedEvent> ev = [g_dev newSharedEvent];
    CHECK("allocator/cb/event created", al && cb && ev);
    [cb beginCommandBufferWithAllocator:al];
    int lkind = present_encode_m4(cb, src, out, whole, g_present_uv[0], &g_fx_present, &g_aa_present);
    [cb endCommandBuffer];
    CHECK("live MPP encode set PRESENT_AA", (lkind & PRESENT_AA) != 0);
    CHECK("live MPP aa_state has is_mpp == 1 and ctl == nil", g_aa_present.is_mpp == 1 && g_aa_present.ctl == nil);
    [g_q4 commit:&cb count:1];
    [g_q4 signalEvent:ev value:1];
    CHECK("live MPP command buffer completed cleanly", [ev waitUntilSignaledValue:1 timeoutMS:10000]);
    aa_note(g_aa_present.ctl);   // nil guard check

    uint8_t *got = (uint8_t *)calloc((size_t)W * H * 4u, 1u);
    [out getBytes:got bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    int changed = 0, flat_changed = 0;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            int d = memcmp(got + 4 * (y * W + x), px + 4 * (y * W + x), 3) != 0;
            changed += d;
            if (d && (y < 8 || y > H - 8)) flat_changed++;
        }
    }
    CHECK("MPP smoothed edge pixels", changed > 20);
    CHECK("MPP left flat border untouched", flat_changed == 0);

    // Verify PGO helper contracts in live TU
    // 1. tstor_get serial mismatch fast return
    g_tstor[7].seq = 2; g_tstor[7].ser = 1001; g_tstor[7].pool = (uintptr_t)0x1234000; g_tstor[7].off = 64;
    const pool_t *tp = NULL; int64_t to = 0;
    CHECK("tstor_get serial mismatch returns 0", tstor_get(7, 1002, &tp, &to) == 0);
    CHECK("tstor_get serial match returns 1", tstor_get(7, 1001, &tp, &to) == 1 && (uintptr_t)tp == 0x1234000 && to == 64);

    // 2. pc_holds 1-branch fast path for REACH_END and REACH_SHORT
    pc_ent pe_end = {.lo = 0x10000, .hi = 0x20000, .end = 0x20000, .lim = 0x20000, .reach = REACH_END};
    pc_ent pe_short = {.lo = 0x10000, .hi = 0x20000, .end = 0x20000, .lim = 0, .reach = REACH_SHORT};
    CHECK("pc_holds REACH_END len=1", pc_holds(&pe_end, 0x15000, 1) == 1);
    CHECK("pc_holds REACH_END len in range", pc_holds(&pe_end, 0x15000, 0x5000) == 1);
    CHECK("pc_holds REACH_END len out of range", pc_holds(&pe_end, 0x15000, 0xc000) == 0);
    CHECK("pc_holds REACH_SHORT len=1 rejected", pc_holds(&pe_short, 0x15000, 1) == 0);
    CHECK("pc_holds REACH_SHORT len>1 in range", pc_holds(&pe_short, 0x15000, 0x4000) == 1);
    CHECK("pc_holds REACH_SHORT len>1 out of range", pc_holds(&pe_short, 0x15000, 0xc000) == 0);

    // 3. gw_put_both updates both g_gw and g_gwx identically
    uint64_t t_lo = 0x40000000ull, t_hi = t_lo + 4096ull * 5ull;
    gw_put_both(t_lo, t_hi, g_done + 10, g_done);
    CHECK("gw_put_both marks g_gw live", gw_live_in(g_gw, t_lo, t_hi) == 1);
    CHECK("gw_put_both marks g_gwx live", gw_live_in(g_gwx, t_lo, t_hi) == 1);

    // 4. passdump() + g_pd_fast state sync
    atomic_store(&g_pd_a0, -1); atomic_store(&g_pd_fast, 0);
    CHECK("passdump off fast-path", passdump() == 0);
    g_kd_force = 1; pd_fast_sync();
    CHECK("passdump honors g_kd_force", passdump() == 1);
    g_kd_force = 0; pd_fast_sync();
    CHECK("passdump returns 0 after clearing g_kd_force", passdump() == 0 && atomic_load(&g_pd_fast) == 0);

    // 5. Bowser hitch shield sweep deferral safety gate
    memset(&dm_gov_ctrl_line_, 0, sizeof dm_gov_ctrl_line_);
    memset(&dm_gov_telem_line_, 0, sizeof dm_gov_telem_line_);
    CHECK("shield_defer_sweeps off when inactive", dm_gov_shield_defer_sweeps() == 0);
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_DEFER_SWEEPS);
    atomic_store(&dm_gov_telem_line_.avail_mb, 3200u);
    atomic_store(&dm_gov_telem_line_.fp_slope_mb, 8);
    CHECK("shield_defer_sweeps active with ample RAM", dm_gov_shield_defer_sweeps() == 1);
    atomic_store(&dm_gov_telem_line_.avail_mb, 1500u);
    CHECK("shield_defer_sweeps blocked under 1800 MB headroom", dm_gov_shield_defer_sweeps() == 0);
    atomic_store(&dm_gov_telem_line_.avail_mb, 3200u);
    atomic_store(&dm_gov_telem_line_.fp_slope_mb, 80);
    CHECK("shield_defer_sweeps blocked under >=64 MB/tick slope", dm_gov_shield_defer_sweeps() == 0);

    res_remove(out); res_remove(src);
    free(px); free(got);
    printf("W56_POSTAA_MPP_AND_PGO: %d checks, %d failed\n", checks, fail);
    return fail ? 1 : 0;
} }
"""


ANE_ZEROCOPY_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_ane.h"
#include "nvn_hyper_gov_pkg.h"

int main(void) { @autoreleasepool {
    if (!nvn_ane_available()) {
        printf("ANE unavailable; skipping\n");
        return 0;
    }
    nvn_ane_model_t *m = nvn_ane_load_mlmodelc("w56_hgov_test", HYPER_GOV_ANE_PKG_HASH,
                                               k_hyper_gov_ane_files, HYPER_GOV_ANE_PKG_FILE_COUNT);
    if (!m) {
        fprintf(stderr, "FAIL: nvn_ane_load_mlmodelc returned NULL\n");
        return 1;
    }
    const int ish[4] = {1, 16, 1, 32};
    const int osh[4] = {1, 12, 1, 1};

    void *in_raw = NULL, *out_aligned_raw = NULL, *out_unaligned_base = NULL;
    if (posix_memalign(&in_raw, 64, 1024) != 0 ||
        posix_memalign(&out_aligned_raw, 64, 128) != 0 ||
        posix_memalign(&out_unaligned_base, 64, 128) != 0) {
        fprintf(stderr, "FAIL: posix_memalign failed\n");
        return 1;
    }
    _Float16 *in_f16 = (_Float16 *)in_raw;
    for (int i = 0; i < 512; i++) in_f16[i] = (_Float16)((float)(i % 19) * 0.05f);

    uint16_t *out_a = (uint16_t *)out_aligned_raw;
    uint16_t *out_u = (uint16_t *)((uint8_t *)out_unaligned_base + 16);   // deliberately 16 B aligned (not 64 B!)
    memset(out_a, 0, 128);
    memset(out_unaligned_base, 0, 128);

    // 1. Aligned caller: warm + repeated 1-pointer identity zero-copy hits
    int zc_a0 = -1, zc_a1 = -1;
    if (!nvn_ane_eval_f16_zero_copy(m, in_f16, ish, out_a, osh, &zc_a0)) {
        fprintf(stderr, "FAIL: aligned eval #0 failed\n");
        return 1;
    }
    uint16_t ref[12];
    memcpy(ref, out_a, sizeof ref);
    for (int it = 0; it < 5; it++) {
        if (!nvn_ane_eval_f16_zero_copy(m, in_f16, ish, out_a, osh, &zc_a1)) {
            fprintf(stderr, "FAIL: aligned eval #%d failed\n", it + 1);
            return 1;
        }
        if (memcmp(out_a, ref, sizeof ref) != 0) {
            fprintf(stderr, "FAIL: aligned eval #%d output drifted\n", it + 1);
            return 1;
        }
    }

    // 2. Unaligned 16 B caller: exercises reusable 64 B bounce buffer (zc == 0, bit-exact parity)
    int zc_u0 = -1, zc_u1 = -1;
    if (!nvn_ane_eval_f16_zero_copy(m, in_f16, ish, out_u, osh, &zc_u0)) {
        fprintf(stderr, "FAIL: unaligned eval #0 failed\n");
        return 1;
    }
    if (zc_u0 != 0) {
        fprintf(stderr, "FAIL: expected zc_u0 == 0 for 16 B-aligned caller, got %d\n", zc_u0);
        return 1;
    }
    if (memcmp(out_u, ref, sizeof ref) != 0) {
        fprintf(stderr, "FAIL: unaligned eval #0 mismatch vs aligned reference\n");
        return 1;
    }
    for (int it = 0; it < 5; it++) {
        memset(out_u, 0, sizeof ref);
        if (!nvn_ane_eval_f16_zero_copy(m, in_f16, ish, out_u, osh, &zc_u1)) {
            fprintf(stderr, "FAIL: unaligned eval #%d failed\n", it + 1);
            return 1;
        }
        if (zc_u1 != 0 || memcmp(out_u, ref, sizeof ref) != 0) {
            fprintf(stderr, "FAIL: unaligned eval #%d zc=%d or parity mismatch\n", it + 1, zc_u1);
            return 1;
        }
    }

    // 3. Explicit aligned call via nvn_ane_eval_f16_aligned (64 B backing for 24 B output)
    memset(out_a, 0, 64);
    if (!nvn_ane_eval_f16_aligned(m, in_f16, ish, out_a, osh, 64u) || memcmp(out_a, ref, sizeof ref) != 0) {
        fprintf(stderr, "FAIL: nvn_ane_eval_f16_aligned mismatch\n");
        return 1;
    }

    nvn_ane_free(m);
    free(in_raw);
    free(out_aligned_raw);
    free(out_unaligned_base);
    printf("W56_ANE_ZEROCOPY PASS (zc_a0=%d zc_a1=%d zc_u0=%d zc_u1=%d)\n", zc_a0, zc_a1, zc_u0, zc_u1);
    return 0;
} }
"""


TEX_ANE_SCRATCH_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define TEX_ANE_STANDALONE 1
#include "nvn_tex_ane.inc"

static const void *g_seen_in[16];
static void *g_seen_out[16];
static int g_eval_calls;

int nvn_ane_eval_f16(nvn_ane_model_t *m, const void *in_f16, const int in_shape[4], void *out_f16, const int out_shape[4]) {
    (void)m; (void)in_shape; (void)out_shape;
    if (g_eval_calls < 16) {
        g_seen_in[g_eval_calls] = in_f16;
        g_seen_out[g_eval_calls] = out_f16;
    }
    g_eval_calls++;
    const size_t plane = 256u * 256u;
    const _Float16 *inp = (const _Float16 *)in_f16;
    _Float16 *outp = (_Float16 *)out_f16;
    for (size_t c = 0; c < 3u; c++) {
        for (size_t i = 0; i < plane; i++) {
            float v = (float)inp[c * plane + i];
            outp[c * plane + i] = (_Float16)((v - 0.5f) * 0.05f);
        }
    }
    return 1;
}

int main(void) { @autoreleasepool {
    int dummy_model = 1;
    nvn_ane_model_t *m = (nvn_ane_model_t *)(void *)&dummy_model;

    // Two single-tile calls (128x128) + one multi-tile call (320x288)
    uint8_t *in1 = (uint8_t *)malloc(128u * 128u * 4u);
    uint8_t *out1a = (uint8_t *)calloc(128u * 128u * 4u, 1u);
    uint8_t *out1b = (uint8_t *)calloc(128u * 128u * 4u, 1u);
    for (size_t i = 0; i < 128u * 128u * 4u; i++) in1[i] = (uint8_t)((i * 37u + 13u) & 255u);

    if (!tex_ane_restore_rgba(m, in1, 128, 128, out1a)) { fprintf(stderr, "FAIL: restore 1a\n"); return 1; }
    if (!tex_ane_restore_rgba(m, in1, 128, 128, out1b)) { fprintf(stderr, "FAIL: restore 1b\n"); return 1; }
    if (memcmp(out1a, out1b, 128u * 128u * 4u) != 0) { fprintf(stderr, "FAIL: single-tile parity\n"); return 1; }

    uint8_t *in2 = (uint8_t *)malloc(320u * 288u * 4u);
    uint8_t *out2 = (uint8_t *)calloc(320u * 288u * 4u, 1u);
    for (size_t i = 0; i < 320u * 288u * 4u; i++) in2[i] = (uint8_t)((i * 53u + 7u) & 255u);
    if (!tex_ane_restore_rgba(m, in2, 320, 288, out2)) { fprintf(stderr, "FAIL: multi-tile restore\n"); return 1; }

    if (g_eval_calls < 6) { fprintf(stderr, "FAIL: expected >=6 eval calls, got %d\n", g_eval_calls); return 1; }
    for (int i = 0; i < g_eval_calls && i < 16; i++) {
        if (((uintptr_t)g_seen_in[i] & 63u) != 0u || ((uintptr_t)g_seen_out[i] & 63u) != 0u) {
            fprintf(stderr, "FAIL: call %d buffer not 64 B aligned (in=%p out=%p)\n", i, g_seen_in[i], g_seen_out[i]);
            return 1;
        }
        if (g_seen_in[i] != g_seen_in[0] || g_seen_out[i] != g_seen_out[0]) {
            fprintf(stderr, "FAIL: call %d did not reuse persistent tile scratch (got %p vs %p)\n", i, g_seen_in[i], g_seen_in[0]);
            return 1;
        }
    }

    // Releasing scratch clears the atomic slot cleanly
    tex_ane_tile_free();
    if (atomic_load(&g_tex_ane_tile_scratch.ptr) != NULL) {
        fprintf(stderr, "FAIL: tex_ane_tile_free did not clear g_tex_ane_tile_scratch\n");
        return 1;
    }

    free(in1); free(out1a); free(out1b); free(in2); free(out2);
    printf("W56_TEX_ANE_SCRATCH PASS (calls=%d, reused_64b_ptr=%p)\n", g_eval_calls, g_seen_in[0]);
    return 0;
} }
"""


def _load_line128_module() -> Any:
    spec = importlib.util.spec_from_file_location("line128", HOST_TESTS_DIR / "line128.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestW56NvnPgoMppFixAndAneZerocopyStatic(unittest.TestCase):
    def test_pure_lf_and_hygiene_contracts(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR found in {p}")

        # env_switches.py --check must pass with 0 undocumented DM_* switches
        env_res = subprocess.run(
            [sys.executable, "-B", str(TOOLS_DIR / "env_switches.py"), "--check"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(
            env_res.returncode,
            0,
            f"env_switches.py --check failed:\nSTDOUT:\n{env_res.stdout}\nSTDERR:\n{env_res.stderr}",
        )

        # Zero new unpadded top-level _Atomic/lock globals in owned files
        line128 = _load_line128_module()
        dm_names = line128.declared([NVN_MTL_M, NVN_ANE_M, NVN_HYPER_GOV_M, NVN_TEX_ANE_INC])
        self.assertIn("g_pd_fast", dm_names)
        shared = line128.declared_shared([NVN_MTL_M, NVN_ANE_M, NVN_HYPER_GOV_M, NVN_TEX_ANE_INC], dm_names)
        for forbidden in ("g_pd_fast", "g_tex_ane_tile_scratch"):
            self.assertNotIn(forbidden, shared, f"{forbidden} must be 128 B cache-line padded")

    def test_postaa_mpp_sigsegv_fix_and_clear_elimination(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        # Preserve aa_mpp_on() body contract (test_w51_ane_polish & test_w52_nvn_tbdr_mpp_diet)
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertRegex(
            aa_mpp_body,
            r"(?:\breturn\s+(?:0|\(?TARGET_OS_IPHONE(?:\s*&&\s*!TARGET_OS_MACCATALYST)?\)?\s*\?\s*1\s*:\s*0);|#else\s+return\s+0;\s*#endif)\s*$",
        )

        # Compile-time check that AA_UV + 8..11 fits before TOUCH_UV
        self.assertIn("_Static_assert(AA_UV + 12 <= TOUCH_UV", mtl)

        # Defensive guard in aa_note()
        aa_note_body = mtl.split("static void aa_note(id<MTLBuffer> ctl) {", 1)[1].split("\n}", 1)[0]
        self.assertIn("ctl.storageMode == MTLStorageModePrivate", aa_note_body)
        self.assertIn("ctl.length < AA_CTL_WORDS * 4", aa_note_body)
        self.assertIn("!ctl.contents", aa_note_body)

        # present_offscreen_m4 and present_now never hand MPP ctl to aa_note
        self.assertIn("aa_ctl = aa.is_mpp ? nil : aa.ctl;", mtl)
        self.assertIn("id<MTLBuffer> aa_ctl = (kind & PRESENT_AA) && !g_aa_present.is_mpp ? g_aa_present.ctl : nil;", mtl)

        # aa_make allocates no Private ctl buffer when use_mpp
        aa_make_body = mtl.split("static int aa_make(", 1)[1].split("static int aa_srgb(", 1)[0]
        self.assertIn("aa->ctl = nil;", aa_make_body)
        self.assertIn("(!use_mpp && !aa->ctl)", aa_make_body)

        # aa_encode initializes indirect args in uvb[AA_UV + 8..11] on CPU and eliminates g_aa_mpp_clr_ps dispatch
        aa_enc_body = mtl.split("static id<MTLTexture> aa_encode(", 1)[1].split("static void aa_note(", 1)[0]
        self.assertIn("uint32_t *ind = (uint32_t *)((float *)uvb.contents + AA_UV + 8);", aa_enc_body)
        self.assertIn("ind[0] = 0u; ind[1] = 1u; ind[2] = 1u; ind[3] = 0u;", aa_enc_body)
        self.assertIn("const uint64_t ind_gpu = uvb.gpuAddress + (AA_UV + 8) * sizeof(float);", aa_enc_body)
        self.assertNotIn("[ce setComputePipelineState:g_aa_mpp_clr_ps]", aa_enc_body)
        # Keep g_aa_mpp_clr_ps symbol for W52 static check compatibility
        self.assertIn("g_aa_mpp_clr_ps", mtl)

    def test_bowser_hitch_shield_and_sweep_deferral_contracts(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        # PSO compile / inflight / upload telemetry publishers
        self.assertGreaterEqual(mtl.count("dm_gov_note_pso_compile(") + mtl.count("dm_gov_note_pso_compile_sync("), 4)
        self.assertGreaterEqual(
            mtl.count("dm_gov_note_pso_inflight(")
            + mtl.count("dm_gov_pso_async_begin(")
            + mtl.count("dm_gov_pso_async_end("),
            2,
        )
        self.assertIn("dm_gov_note_upload_bytes((uint64_t)total_up);", mtl)

        # mtl_sub_commit defers ONLY ghost_commit + shared_idle_commit when no pressure, never tex_idle_commit
        sub_commit = mtl.split("uint64_t mtl_sub_commit(void) {", 1)[1].split("treg_res_check();", 1)[0]
        self.assertIn("dm_gov_shield_defer_sweeps()", sub_commit)
        self.assertIn("!atomic_load_explicit(&g_mp_cur, memory_order_relaxed)", sub_commit)
        self.assertIn("!tu_low_or_burst()", sub_commit)
        # tex_idle_commit must sit outside the defer_idle block
        after_if = sub_commit.split("shared_idle_commit();", 1)[1]
        self.assertIn("}\n    tex_idle_commit();", after_if)

        # tu_due defers routine idle sweep ONLY when !low && !burst && !foot_hi && !g_mp_cur
        tu_due_body = mtl.split("static void tu_due(void) {", 1)[1].split("static tu_dead_stats tu_press_warning(", 1)[0]
        self.assertIn(
            "if (!low && !burst && !foot_hi && !atomic_load_explicit(&g_mp_cur, memory_order_relaxed) && !gov_mem_tight_now() && dm_gov_shield_defer_sweeps()) return;",
            tu_due_body,
        )

    def test_top10_nvn_mtl_pgo_diet_and_t_chain_cut_contracts(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        # 1. tstor_get early serial check before pool/off load & acquire fence
        tstor_body = mtl.split("static inline int tstor_get(", 1)[1].split("\n}", 1)[0]
        self.assertLess(tstor_body.index("if (s != ser) return 0;"), tstor_body.index("atomic_thread_fence(memory_order_acquire)"))

        # 2. Single-TLS-probe pc_lookup, precomputed lim in pc_holds, no double pc_get in mtl_gpu_addr_len
        self.assertIn("static inline const pc_ent *pc_lookup(", mtl)
        self.assertIn("if (addr + len > c->lim) return 0;", mtl)
        self.assertIn("static __attribute__((noinline)) int mtl_gpu_addr_slow(", mtl)

        # 3. Precomputed bl_conv_ok + has_bl_live, inline bind_sid, cached pkind, preserved g_bl_live_rmu_skips
        self.assertIn("bl_conv_ok[NVN_REFL_MAXB]", mtl)
        self.assertIn("has_bl_live", mtl)
        self.assertIn("static inline int bind_sid(", mtl)
        self.assertIn("const int pkind = args_pkind(sh);", mtl)
        self.assertIn("g_bl_live_rmu_skips++", mtl)

        # 4. Inline op_next + noinline op_next_ctrl
        self.assertIn("static __attribute__((noinline)) int op_next_ctrl(", mtl)
        self.assertIn("static inline int op_next(", mtl)
        self.assertIn("__builtin_expect(h.op > OP_CALL && h.op != OP_MULTI_DRAW, 1)", mtl)

        # 5. Inline rmu_lock + noinline rmu_lock_slow + tex_slot_h fast path
        self.assertIn("static __attribute__((noinline)) void rmu_lock_slow(", mtl)
        self.assertIn("static inline void rmu_lock(void)", mtl)
        self.assertIn("if (__builtin_expect(reg < 32u, 1)) return tex[reg];", mtl)

        # 6. 1-byte relaxed passdump() + hoisted allocprof_level() in mtl_exec
        self.assertIn("DM_LINE(_Atomic uint8_t, g_pd_fast, 2);", mtl)
        self.assertIn("const int pd = passdump();", mtl)
        self.assertIn("static inline int allocprof_level(void)", mtl)
        self.assertIn("const int ap_lvl = allocprof_level();", mtl)

        # 7. Fused gw_put_both
        self.assertIn("static void gw_put_both(", mtl)

        # 8. pr_addr_id same-arena test + 32-slot direct-mapped memo
        self.assertIn("PRAR_MEMO_N = 32", mtl)
        self.assertIn("g_pr_memo[PRAR_MEMO_N]", mtl)
        self.assertIn("const prar_t *q = (v - p_gpu < p_len) ? p : prar_find(v);", mtl)

        # 9. Inline bp_now
        self.assertIn("static inline uint64_t bp_now(void)", mtl)

        # 10. t_chain_cut.m spin_hook calls clock_gettime_nsec_np directly
        chain_cut = T_CHAIN_CUT_M.read_text(encoding="utf-8")
        spin_line = [ln for ln in chain_cut.splitlines() if "spin_hook(void)" in ln]
        self.assertEqual(len(spin_line), 1)
        self.assertIn("clock_gettime_nsec_np(CLOCK_UPTIME_RAW)", spin_line[0])
        self.assertNotIn("bp_now()", spin_line[0])

    def test_ane_zerocopy_and_tex_ane_contracts(self) -> None:
        ane_h = NVN_ANE_H.read_text(encoding="utf-8")
        self.assertIn("int nvn_ane_eval_f16_aligned(", ane_h)

        hgov = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        self.assertNotIn("extern int nvn_ane_eval_f16_aligned(", hgov)

        ane_m = NVN_ANE_M.read_text(encoding="utf-8")
        # Preserve W52 strided fallback contracts
        self.assertIn("NSArray<NSNumber *> *yst = y.strides;", ane_m)
        self.assertIn("const int packed = (s0 == p0 && s1 == p1 && s2 == p2 && s3 == p3);", ane_m)
        self.assertIn("if (bytes == out_f16 && packed)", ane_m)
        self.assertIn("memmove(dr, sr, row_bytes);", ane_m)
        # New W56 identity fast path + reusable 64 B bounce buffer
        self.assertIn("__strong MLMultiArray *out_arr;", ane_m)
        self.assertIn("void *zc_bounce;", ane_m)
        self.assertIn("if (cached && cached->out_arr && y == cached->out_arr)", ane_m)
        self.assertIn("posix_memalign(&bp, 64u, bounce_bytes)", ane_m)
        self.assertIn("free(m->cache[i].zc_bounce);", ane_m)

        tex_inc = NVN_TEX_ANE_INC.read_text(encoding="utf-8")
        # Keep calling nvn_ane_eval_f16 (not nvn_ane_eval_f16_aligned directly) for W51 standalone mock
        self.assertNotIn("nvn_ane_eval_f16_aligned(", tex_inc)
        self.assertGreaterEqual(tex_inc.count("nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh)"), 2)
        self.assertIn("g_tex_ane_tile_scratch", tex_inc)
        self.assertIn("tex_ane_tile_take(", tex_inc)
        self.assertIn("tex_ane_tile_put(", tex_inc)
        self.assertIn("tex_ane_tile_free();", tex_inc)
        self.assertIn("id<MTLBuffer> stg = up_shared_alloc(bytes, &stg_off);", tex_inc)


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 + CoreML ANE hardware tests run on macOS arm64")
class TestW56NvnPgoMppFixAndAneZerocopyDarwin(unittest.TestCase):
    def test_postaa_mpp_sigsegv_guard_and_metal_validation(self) -> None:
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

        def build_and_run(td_path: Path, name: str, src_path: Path, *, link_hle: bool, mtl_debug: bool) -> str:
            exe = td_path / name
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function",
                "-Werror=implicit-function-declaration",
                "-Werror=int-conversion",
                "-Werror=incompatible-function-pointer-types",
                "-fobjc-arc", "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}", f"-I{ZSTD_DIR}", f"-I{NVN_DIR / 'include'}",
                f"-I{NVN_DIR}", f"-I{HOST_DIR}",
                f"-I{game_h_dir}", f"-I{msl_h_dir}",
                "-o", str(exe), str(src_path),
            ]
            if link_hle:
                cmd.append(str(NVN_DIR / "hle_nvn.c"))
            cmd.extend([
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"),
                str(zstd_obj),
                *gfx_srcs,
                "-framework", "Metal", "-framework", "MetalFX",
                "-framework", "Foundation", "-framework", "IOKit",
                "-framework", "QuartzCore", "-framework", "ImageIO",
                "-framework", "CoreGraphics", "-framework", "UniformTypeIdentifiers",
                "-framework", "CoreML", "-framework", "IOSurface",
            ])
            cc = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, f"{name} compile failed:\n{cc.stderr}")
            run_env = dict(os.environ)
            if mtl_debug:
                run_env["MTL_DEBUG_LAYER"] = "1"
            else:
                run_env.pop("MTL_DEBUG_LAYER", None)
            res = subprocess.run([str(exe)], env=run_env, capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write(f"\n[w56 {name}]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"{name} failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            return res.stdout

        with tempfile.TemporaryDirectory(prefix="w56_mpp_fix_") as td:
            tdir = Path(td)
            out_aa = build_and_run(tdir, "t_post_aa", T_POST_AA_M, link_hle=False, mtl_debug=False)
            self.assertIn("0 failed", out_aa)

            src = tdir / "t_w56_mpp_harness.m"
            src.write_text(POST_AA_MPP_HARNESS_M, encoding="utf-8", newline="\n")
            out_mpp = build_and_run(tdir, "t_w56_mpp_harness", src, link_hle=True, mtl_debug=True)
            self.assertIn("0 failed", out_mpp)

    def test_ane_zerocopy_identity_and_unaligned_bounce(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w56_ane_zc_") as td:
            tdir = Path(td)
            src = tdir / "ane_zc.m"
            exe = tdir / "ane_zc"
            src.write_text(ANE_ZEROCOPY_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    f"-I{NVN_DIR}",
                    str(src), str(NVN_ANE_M),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"ANE zero-copy harness compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w56 ane zerocopy]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"ANE zero-copy harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertTrue("W56_ANE_ZEROCOPY PASS" in res.stdout or "ANE unavailable" in res.stdout)

    def test_tex_ane_persistent_tile_scratch_reuse_and_parity(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w56_tex_scratch_") as td:
            tdir = Path(td)
            src = tdir / "tex_scratch.m"
            exe = tdir / "tex_scratch"
            src.write_text(TEX_ANE_SCRATCH_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}", f"-I{HOST_DIR}",
                    str(src),
                    "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"tex_ane scratch harness compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w56 tex_ane scratch]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"tex_ane scratch harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("W56_TEX_ANE_SCRATCH PASS", res.stdout)


if __name__ == "__main__":
    unittest.main()
