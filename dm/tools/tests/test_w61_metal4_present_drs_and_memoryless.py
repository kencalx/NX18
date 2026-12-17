"""Wave 61 Track 3 (W61-3) verification suite:
Metal 4 G19P Present & Auto-HDR Shader Diet, Zero-Upgrade DRS,
Shared fb_snap Placement Heap, Cropped g_snap Ring, Memoryless RTs,
Barrier Diet, 2P+4E QoS, ProMotion link_range, SCREEN Blend, NvLazy pcm_run,
Small-Asset Direct Deswizzle, NEON Index/Prim & Live-Menu Fix.
"""

from __future__ import annotations

import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
PRESENT_METAL = REPO_ROOT / "dm" / "gfx" / "msl" / "present.metal"
NVN_AUTOHDR_INC = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_autohdr.inc"
NVN_NDVE_INC = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_ndve.inc"
NVN_MTL_M = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_mtl.m"
NVN_GEOMETRY_INC = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_geometry.inc"
NVN_PRIMITIVE_H = REPO_ROOT / "dm" / "gfx" / "nvn" / "nvn_primitive.h"
NVN_DESWIZZLE_GPU_M = REPO_ROOT / "dm" / "gfx" / "tex" / "nvn_deswizzle_gpu.m"
TEST_LIVE_MENU = REPO_ROOT / "dm" / "ios" / "tests" / "test_live_menu_wiring.py"
TEST_TOUCH_DRAW = REPO_ROOT / "dm" / "ios" / "tests" / "test_touch_draw_wiring.py"
THIS_FILE = Path(__file__).resolve()

OWNED_FILES = [
    PRESENT_METAL,
    NVN_AUTOHDR_INC,
    NVN_NDVE_INC,
    NVN_MTL_M,
    NVN_GEOMETRY_INC,
    NVN_PRIMITIVE_H,
    NVN_DESWIZZLE_GPU_M,
    TEST_LIVE_MENU,
    TEST_TOUCH_DRAW,
    THIS_FILE,
]


def _extract_fn_body(text: str, sig: str) -> str:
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


def _strip_comments(src: str) -> str:
    no_block = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//[^\n]*", "", no_block)


def _branchless_vconv_uf(v: int, mbits: int) -> float:
    e = (v >> mbits) & 31
    m = v & ((1 << mbits) - 1)
    exp_norm = (e + 112) + (112 if e == 31 else 0)
    bits_norm = (exp_norm << 23) | (m << (23 - mbits))
    scale_bits = (113 - mbits) << 23
    f_norm = struct.unpack("<f", struct.pack("<I", bits_norm))[0]
    f_scale = struct.unpack("<f", struct.pack("<I", scale_bits))[0]
    return f_norm if e else float(m) * f_scale


def _ref_vconv_uf(v: int, mbits: int) -> float:
    e = (v >> mbits) & 31
    m = v & ((1 << mbits) - 1)
    if e == 0:
        return math.ldexp(float(m), -14 - mbits)
    if e == 31:
        return math.nan if m else math.inf
    return math.ldexp(1.0 + float(m) / float(1 << mbits), e - 15)


class TestW61InvariantsAndHygiene(unittest.TestCase):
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

    def test_dmsh_chain_unchanged(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "gfx" / "tools" / "dmsh_chain.py")],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.strip(), "2fb3624b0bd1")


class TestW61Task1PresentAndAutoHdrDiet(unittest.TestCase):
    def test_present_metal_fused_downsample_srgb_and_smooth_sram(self) -> None:
        src = PRESENT_METAL.read_text(encoding="utf-8")
        code = _strip_comments(src)
        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals: {unsuffixed}")
        self.assertEqual(re.findall(r"\bpow\s*\(", code), [])

        ds = _extract_fn_body(src, "kernel void autohdr_downsample(")
        self.assertIn("texture2d<half, access::write> box_tex [[texture(2)]]", ds)
        self.assertIn("bool src_is_linear = (p.flags & 4u) != 0u;", ds)
        self.assertIn("bool fuse_box = (p.flags & 8u) != 0u && nt.x == 16u && nt.y == 16u;", ds)
        self.assertIn("for (uint ty = 0u; ty < 2u; ty++)", ds)
        self.assertIn("for (uint tx = 0u; tx < 2u; tx++)", ds)
        self.assertIn("float y_lin = y_sum * 0.25f;", ds)
        self.assertIn("ah_srgb_to_p3_exp(", ds)
        self.assertIn("threadgroup half4 tg_f[16][16];", ds)
        self.assertIn("box_tex.write(", ds)

        # Keep standalone autohdr_coarse_box symbol intact for reflection / W55
        self.assertIn("kernel void autohdr_coarse_box(", src)

        sm = _extract_fn_body(src, "kernel void autohdr_gain_smooth(")
        self.assertIn("threadgroup half4 tg_tile[20][20];", sm)
        self.assertNotIn("threadgroup half4 tg_s[32][32];", sm)
        self.assertIn("1.0h / (1.0h + d2)", sm)
        self.assertIn("fma(3.0f, saturate(1.0f - gn), 1.0f)", sm)

    def test_autohdr_inc_srgb_view_fused_box_qos_and_lazy_mpp(self) -> None:
        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        self.assertIn("static MTLResourceID autohdr_srgb_src_rid_locked(", ah)
        self.assertIn("MTLPixelFormatRGBA8Unorm_sRGB", ah)
        self.assertIn("MTLPixelFormatBGRA8Unorm_sRGB", ah)
        self.assertIn("MTLTextureUsagePixelFormatView", ah)
        self.assertIn("static id<MTLTexture> autohdr_neural_encode_tex(", ah)
        self.assertIn("int fuse_box = (!probe_only && !mpp_cad_skip && g_ah_box != nil);", ah)
        self.assertIn("(src_is_linear ? 4u : 0u) | (fuse_box ? 8u : 0u)", ah)
        self.assertIn("if (!fuse_box) {", ah)
        self.assertIn("if (ane_ready_now)", ah)
        self.assertIn("if (!autohdr_mpp_init_locked())", ah)
        self.assertIn("MTL4VisibilityOptions start_vis = src_standalone ? MTL4VisibilityOptionDevice : resource_vis();", ah)

        init_fn = _extract_fn_body(ah, "static void autohdr_ane_init_locked(void) {")
        self.assertIn("QOS_CLASS_USER_INITIATED", init_fn)
        self.assertIn("QOS_CLASS_UTILITY", init_fn)
        self.assertLess(init_fn.index("g_ah_ane_q ="), init_fn.index("g_ah_ane_load_q ="))

        dm_names = set(re.findall(r'"(DM_[A-Z0-9_]+)"', ah))
        self.assertTrue(dm_names.issubset({"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"}))

    def test_ndve_inc_qos_swap(self) -> None:
        nd = NVN_NDVE_INC.read_text(encoding="utf-8")
        build_fn = _extract_fn_body(nd, "static void ndve_build(void) {")
        self.assertIn("QOS_CLASS_UTILITY", build_fn)
        self.assertNotIn("QOS_CLASS_USER_INITIATED", build_fn)

        start_fn = _extract_fn_body(nd, "static void ndve_ane_start(const void *w_cpu) {")
        self.assertIn("dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0)", start_fn)
        self.assertIn("dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)", start_fn)


class TestW61Task2ZeroUpgradeDrs(unittest.TestCase):
    def test_upgrade_learn_exact_and_shape_tracking(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        q_fn = _extract_fn_body(mtl, "static int upgrade_learn_query(")
        n_fn = _extract_fn_body(mtl, "static void upgrade_learn_note(")
        self.assertIn("e->distinct_cnt >= 2u", q_fn)
        self.assertIn("e->aspect_q8 == aq8", q_fn)
        self.assertIn("e->first_pool != t->pool || e->first_off != t->off", n_fn)
        self.assertIn("e->distinct_cnt = 2u;", n_fn)

        iu_fn = _extract_fn_body(mtl, "static MTLTextureUsage img_usage(")
        self.assertIn("upgrade_learn_query(t, &lu, &lapf);", iu_fn)
        self.assertIn("!(t->d.flags & NVN_TEXTURE_FLAGS_IMAGE) && !learned_img", iu_fn)

        td_fn = _extract_fn_body(mtl, "static MTLTextureDescriptor *tex_desc(")
        self.assertIn("if (lu & MTLTextureUsagePixelFormatView) d.usage |= MTLTextureUsagePixelFormatView;", td_fn)
        self.assertIn("if ((lu & MTLTextureUsageRenderTarget) && !fmt_compressed(t->d.format)) d.usage |= MTLTextureUsageRenderTarget;", td_fn)

        tm_fn = _extract_fn_body(mtl, "static id<MTLTexture> tex_mtl_(")
        self.assertIn("upgrade_learn_query(t, &lu, &lapf) && pf_r32i(lapf)", tm_fn)
        self.assertIn("NvAtomicRaw *own = [NvAtomicRaw new];", tm_fn)

        tu_fn = _extract_fn_body(mtl, "static id<MTLTexture> tex_upgrade(")
        self.assertIn("upgrade_learn_note(t, learn_u, learn_apf);", tu_fn)


class TestW61Task3FbSnapHeapCroppedSnapAndMemoryless(unittest.TestCase):
    def test_shared_fb_snap_placement_heap(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic unsigned, g_fb_heap_n, 0);", mtl)
        rvis = _extract_fn_body(mtl, "static inline MTL4VisibilityOptions resource_vis(void) {")
        self.assertIn("g_fb_heap_n", rvis)

        place_fn = _extract_fn_body(mtl, "static id<MTLTexture> fb_heap_place(")
        self.assertIn("MTLHeapTypePlacement", place_fn)
        self.assertIn("newTextureWithDescriptor:d offset:0", place_fn)
        self.assertIn("fb_heap_in_use_by_draw(", place_fn)
        self.assertIn("fb_heap_retire_siblings(old_h, g_fence + 1);", place_fn)

        snap_fn = _extract_fn_body(mtl, "static fb_cache_t *fb_snap_shape(")
        self.assertIn("fb_heap_place(d, &e->fb_heap)", snap_fn)
        self.assertIn("fb_heap_invalidate_siblings(e->fb_heap, e);", snap_fn)

        trim_fn = _extract_fn_body(mtl, "static uint64_t fb_trim(")
        self.assertIn("g_fb_heaps[hi].heap", trim_fn)
        self.assertIn("atomic_fetch_sub_explicit(&g_fb_heap_n, 1, memory_order_relaxed);", trim_fn)

        prep_fn = _extract_fn_body(mtl, "static void fb_prepare(")
        self.assertIn("if (e->fb_heap) g_blit_alias = 1;", prep_fn)

    def test_cropped_g_snap_present_ring(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        st = _extract_fn_body(mtl, "static uint64_t snap_take(")
        self.assertIn("MTLRegion rg = snap_region(src, crop);", st)
        self.assertIn("dst.width < rg.size.width || dst.height < rg.size.height", st)
        self.assertIn("destinationOrigin:MTLOriginMake(0, 0, 0)", st)
        self.assertIn("out_crop[0] = 0; out_crop[1] = 0; out_crop[2] = (int)rg.size.width; out_crop[3] = (int)rg.size.height;", st)

        pe = _extract_fn_body(mtl, "static uint64_t present_enqueue(")
        self.assertIn("snap_take(src, scrop, &snap_tex, snap_crop)", pe)
        self.assertIn("if (ss) memcpy(it->crop, snap_crop, sizeof it->crop);", pe)

    def test_memoryless_unblocking(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        el = _extract_fn_body(mtl, "static int ml_eligible(")
        self.assertIn("int is_rh = objc_getAssociatedObject(mt, &g_rh_owner_key) != nil;", el)
        self.assertIn("if (mt.heap && !is_rh) return 0;", el)
        self.assertIn("MTLTextureType2DArray", el)
        self.assertIn("MTLTextureType2DMultisampleArray", el)
        self.assertIn("(t->d.flags & NVN_TEXTURE_FLAGS_IMAGE) && (lossy_img_seen(t) || (mt.usage & MTLTextureUsageShaderWrite))", el)

        pr = _extract_fn_body(mtl, "static id<MTLTexture> ml_promote(")
        self.assertIn("uint64_t saved = rh_tex_bytes(cur, 0);", pr)

        ip = _extract_fn_body(mtl, "static void image_prepare_(")
        self.assertIn('ml_disqualify(image.serial, &image, "image_prepare")', ip)


class TestW61Task4BarriersQosCadenceBlendPcmDeswzNeonAndLiveMenu(unittest.TestCase):
    def test_metal4_barrier_diet(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("static inline MTL4VisibilityOptions present_src_vis(", mtl)
        for fn_sig in (
            "static id<MTLTexture> fx_encode(",
            "static id<MTLTexture> aa_encode(",
            "static int present_encode_m4_ex(",
            "static uint64_t snap_take(",
        ):
            fn = _extract_fn_body(mtl, fn_sig)
            self.assertIn("present_src_vis(", fn, fn_sig)

        up_b = _extract_fn_body(mtl, "static void up_begin(void) {")
        up_f = _extract_fn_body(mtl, "static void up_flush(void) {")
        up_s = _extract_fn_body(mtl, "static id<MTLBuffer> up_big_src(")
        self.assertIn("g_up_big_alias ? resource_vis() : MTL4VisibilityOptionDevice", up_b)
        self.assertIn("g_up_big_alias ? resource_vis() : MTL4VisibilityOptionDevice", up_f)
        self.assertIn("g_up_big_alias = 1;", up_s)

    def test_2p_ios_qos_and_demanded_pso_queues(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        geo = NVN_GEOMETRY_INC.read_text(encoding="utf-8")

        self.assertIn("static inline int mtl_is_2p_ios(void) {", mtl)
        self.assertIn("PW_JOBS_DEF", _extract_fn_body(mtl, "static int pw_jobs(void) {"))
        self.assertNotIn("? 2 :", _extract_fn_body(mtl, "static int pw_jobs(void) {"))
        self.assertIn("mtl_is_2p_ios() && __atomic_load_n(&g_present_n", _extract_fn_body(mtl, "static dispatch_queue_t fwire_q(void) {"))

        lza = _extract_fn_body(mtl, "static void lz_ahead_start(")
        self.assertNotIn("DISPATCH_BLOCK_ENFORCE_QOS_CLASS", _strip_comments(lza))
        self.assertIn("mtl_is_2p_ios()", lza)

        self.assertIn("mtl_is_2p_ios()", _extract_fn_body(mtl, "static int pso_pend_kick_d("))
        self.assertIn("mtl_is_2p_ios()", _extract_fn_body(mtl, "static void pso_bg_look("))
        self.assertIn("mtl_is_2p_ios()", _extract_fn_body(mtl, "static int aa_pipelines_start(void) {"))

        dem = _extract_fn_body(mtl, "static dispatch_queue_t pp_live_demand_queue(void) {")
        self.assertIn("nx_thermal_fast() < 1 && !pso_spec_storm_gate()", dem)
        self.assertIn("pp_demand_queue()", dem)

        gm = _extract_fn_body(geo, "static id<MTLRenderPipelineState> geo_mesh_pso_for(")
        self.assertIn("dm_gov_note_pso_compile(1);", gm)
        self.assertIn("pp_live_demand_queue()", gm)

        me = _extract_fn_body(geo, "static id<MTLRenderPipelineState> mtk_pend_enqueue_ex(")
        self.assertIn("if (demanded) dm_gov_note_pso_compile(1);", me)
        self.assertIn("if (demanded) dispatch_async(pp_live_demand_queue()", me)
        self.assertIn("else dispatch_async(pp_bg_queue()", me)

    def test_link_range_cadence_and_thread_safe_aa_mpp(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        gov_fn = _extract_fn_body(mtl, "static int link_gov_cadence_hz(void) {")
        self.assertIn("#ifdef NX_GOV_CADENCE_API", gov_fn)
        self.assertIn("dm_gov_cadence_target_hz()", gov_fn)

        lr = _extract_fn_body(mtl, "static CAFrameRateRange link_range(int mode) {")
        self.assertIn("gov_hz == 40 || gov_hz == 48 || gov_hz == 80 || gov_hz == 96", lr)

        aa_on = _extract_fn_body(mtl, "static int aa_mpp_on(void) {")
        aa_mk = _extract_fn_body(mtl, "static void aa_pipelines_make(void) {")
        self.assertIn('front_env_copy("DM_POST_AA_MPP"', aa_on)
        self.assertIn('front_env_copy("DM_POST_AA_MPP"', aa_mk)

    def test_screen_blend_nvlazy_pcm_deswizzle_and_neon(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        ab = _extract_fn_body(mtl, "static blend_st adv_blend(blend_st b) {")
        self.assertIn("[NVN_BLEND_ADVANCED_MODE_SCREEN] = {O, NVN_BLEND_FUNC_ONE_MINUS_SRC_COLOR, O, ISA}", ab)
        self.assertIn("b.adv == NVN_BLEND_ADVANCED_MODE_SCREEN", ab)

        pcm = _extract_fn_body(mtl, "static int pcm_run(")
        self.assertIn("NvLazy *lz = lz_of(t, NULL);", pcm)
        self.assertNotIn("|| lz_of(t, NULL) ||", pcm)

        deswz = NVN_DESWIZZLE_GPU_M.read_text(encoding="utf-8")
        ds_fn = _extract_fn_body(deswz, "int nvn_deswz_gpu_direct_supported(const nvn_texdesc *d) {")
        self.assertIn("65536ull", ds_fn)
        self.assertIn("d->target == 1 || d->target == 2 || d->target == 4", ds_fn)

        self.assertIn("vmovl_high_u8", mtl)
        self.assertIn("vminvq_u16", _extract_fn_body(mtl, "static void ix_minmax("))
        self.assertIn("vminvq_u16", _extract_fn_body(NVN_GEOMETRY_INC.read_text(encoding="utf-8"), "static size_t geo_read_indices("))
        prim = NVN_PRIMITIVE_H.read_text(encoding="utf-8")
        self.assertIn("<arm_neon.h>", prim)
        self.assertIn("vst3q_u32", prim)
        self.assertIn("nvn_prim_store2_quads_neon", prim)

    def test_branchless_vconv_uf_bit_exact_all_patterns(self) -> None:
        for mbits in (5, 6):
            for v in range(1 << (5 + mbits)):
                got = _branchless_vconv_uf(v, mbits)
                ref = _ref_vconv_uf(v, mbits)
                if math.isnan(ref):
                    self.assertTrue(math.isnan(got), f"mbits={mbits} v={v:#x}: expected NaN, got {got}")
                else:
                    self.assertEqual(
                        struct.pack("<f", got),
                        struct.pack("<f", ref),
                        f"mbits={mbits} v={v:#x}: got {got!r} != ref {ref!r}",
                    )

    def test_live_menu_fix_in_present_encode_m4_ex(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        pres = _extract_fn_body(mtl, "static int present_encode_m4_ex(")
        self.assertIn("int aam = aa ? aa_mode(live) : AA_OFF;", pres)
        self.assertIn("int fxm = fx ? fx_mode(live) : UP_OFF;", pres)
        self.assertIn("(is_hdr_src || heat_fx_off) ? DM_FX_REFUSED", pres)
        self.assertIn("if (heat_fx_off && live) { (void)present_sharpen(live, 0, tex_pf, 0); }", pres)
        self.assertIn("float sharp = heat_fx_off ? 0.0f : present_sharpen(", pres)


DARWIN_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_primitive.h"

static inline float vconv_uf_branchless(uint32_t v, int mbits) {
    uint32_t e = (v >> mbits) & 31u, m = v & ((1u << mbits) - 1u);
    uint32_t exp_norm = (e + 112u) + (e == 31u ? 112u : 0u);
    uint32_t bits_norm = (exp_norm << 23) | (m << (23 - mbits));
    uint32_t scale_bits = (uint32_t)(113 - mbits) << 23;
    float f_norm, f_scale;
    memcpy(&f_norm, &bits_norm, 4);
    memcpy(&f_scale, &scale_bits, 4);
    return e ? f_norm : (float)m * f_scale;
}

static uint32_t ref_expand_primitive(uint32_t *out, const uint8_t *src, uint32_t count,
                                     unsigned bytes, unsigned primitive, int restart, uint32_t restart_index) {
    uint32_t used = 0, have = 0, first = 0, previous = 0, quad[4];
    for (uint32_t i = 0; i < count; i++) {
        uint32_t index = 0;
        if (bytes == 1) index = src[i];
        else if (bytes == 2) { uint16_t val; memcpy(&val, src + (size_t)i * 2, 2); index = val; }
        else memcpy(&index, src + (size_t)i * 4, 4);
        if (restart && index == restart_index) { have = 0; continue; }
        if (primitive == 6) {
            if (!have) first = index;
            else if (have >= 2) { out[used++] = first; out[used++] = previous; out[used++] = index; }
            previous = index;
            if (have < 2) have++;
        } else {
            quad[have++] = index;
            if (have == 4) {
                out[used++] = quad[0]; out[used++] = quad[1]; out[used++] = quad[2];
                out[used++] = quad[0]; out[used++] = quad[2]; out[used++] = quad[3];
                have = 0;
            }
        }
    }
    return used;
}

typedef struct {
    float crop[4];
    float clamp_uv[4];
    uint32_t gw, gh;
    uint32_t ml_stride;
    uint32_t flags;
} AutoHdrParamsHost;

typedef struct {
    uint32_t sum_luma_q10, hi_pixels, total_cnt, max_gain_q10, sum_hi_q10, cut, pad0, pad1;
} AutoHdrStatHost;

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: harness <present.metallib>\n"); return 2; }

        // 1. Verify NEON nvn_expand_primitive & branchless vconv_uf parity
        uint32_t out_fast[4096], out_ref[4096];
        uint8_t ibuf[2048];
        for (size_t i = 0; i < sizeof(ibuf); i++) ibuf[i] = (uint8_t)((i * 37u + 13u) & 0xffu);
        for (unsigned bytes = 1; bytes <= 4; bytes *= 2) {
            for (unsigned prim = 6; prim <= 7; prim++) {
                for (uint32_t cnt = 0; cnt <= 67; cnt++) {
                    uint32_t n0 = nvn_expand_primitive(out_fast, ibuf, cnt, bytes, prim, 0, 0xffffu);
                    uint32_t n1 = ref_expand_primitive(out_ref, ibuf, cnt, bytes, prim, 0, 0xffffu);
                    if (n0 != n1 || (n0 && memcmp(out_fast, out_ref, n0 * 4) != 0)) {
                        fprintf(stderr, "FAIL expand_primitive bytes=%u prim=%u cnt=%u\n", bytes, prim, cnt);
                        return 1;
                    }
                }
            }
        }
        for (int mbits = 5; mbits <= 6; mbits++) {
            for (uint32_t v = 0; v < (1u << (5 + mbits)); v++) {
                uint32_t e = (v >> mbits) & 31u, m = v & ((1u << mbits) - 1u);
                float ref = !e ? ldexpf((float)m, -14 - mbits) : (e == 31u ? (m ? NAN : INFINITY) : ldexpf(1.0f + (float)m / (float)(1u << mbits), (int)e - 15));
                float got = vconv_uf_branchless(v, mbits);
                if (isnan(ref)) {
                    if (!isnan(got)) { fprintf(stderr, "FAIL vconv_uf NaN mbits=%d v=%u\n", mbits, v); return 1; }
                } else if (memcmp(&ref, &got, 4) != 0) {
                    fprintf(stderr, "FAIL vconv_uf mbits=%d v=%u got=%g ref=%g\n", mbits, v, got, ref);
                    return 1;
                }
            }
        }

        // 2. Live Metal 4 GPU check under MTL_DEBUG_LAYER=1
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "No Metal device\n"); return 0; }
        NSError *err = nil;
        NSURL *libUrl = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        id<MTLLibrary> lib = [dev newLibraryWithURL:libUrl error:&err];
        if (!lib) { fprintf(stderr, "Failed to load metallib: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLFunction> fnDown = [lib newFunctionWithName:@"autohdr_downsample"];
        id<MTLFunction> fnBox = [lib newFunctionWithName:@"autohdr_coarse_box"];
        id<MTLFunction> fnSmooth = [lib newFunctionWithName:@"autohdr_gain_smooth"];
        if (!fnDown || !fnBox || !fnSmooth) { fprintf(stderr, "Missing kernel functions\n"); return 1; }
        id<MTLComputePipelineState> psoDown = [dev newComputePipelineStateWithFunction:fnDown error:&err];
        id<MTLComputePipelineState> psoSmooth = [dev newComputePipelineStateWithFunction:fnSmooth error:&err];
        if (!psoDown || !psoSmooth) { fprintf(stderr, "Failed PSO build: %s\n", err.localizedDescription.UTF8String); return 1; }

        // Test fused autohdr_downsample (_sRGB view, flags = 4 | 8) + autohdr_gain_smooth (20x20 SRAM)
        MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:480 height:270 mipmapped:NO];
        sd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        sd.storageMode = MTLStorageModeShared;
        id<MTLTexture> srcUnorm = [dev newTextureWithDescriptor:sd];
        uint8_t *px = calloc(480 * 270 * 4, 1);
        memset(px, 240, 480 * 270 * 4);
        [srcUnorm replaceRegion:MTLRegionMake2D(0, 0, 480, 270) mipmapLevel:0 withBytes:px bytesPerRow:480 * 4];
        free(px);
        id<MTLTexture> srcSrgb = [srcUnorm newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];

        MTLTextureDescriptor *fd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:240 height:135 mipmapped:NO];
        fd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        fd.storageMode = MTLStorageModePrivate;
        id<MTLTexture> feat0 = [dev newTextureWithDescriptor:fd];

        MTLTextureDescriptor *bd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:60 height:34 mipmapped:NO];
        bd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        bd.storageMode = MTLStorageModeShared;
        id<MTLTexture> boxTex = [dev newTextureWithDescriptor:bd];

        MTLTextureDescriptor *gd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:240 height:135 mipmapped:NO];
        gd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        gd.storageMode = MTLStorageModeShared;
        id<MTLTexture> gainRaw = [dev newTextureWithDescriptor:gd];
        id<MTLTexture> gainPrev = [dev newTextureWithDescriptor:gd];
        id<MTLTexture> gainCur = [dev newTextureWithDescriptor:gd];

        MTLSamplerDescriptor *smpd = [MTLSamplerDescriptor new];
        smpd.minFilter = MTLSamplerMinMagFilterLinear;
        smpd.magFilter = MTLSamplerMinMagFilterLinear;
        smpd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        smpd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:smpd];

        id<MTLBuffer> statBuf = [dev newBufferWithLength:sizeof(AutoHdrStatHost) options:MTLResourceStorageModeShared];
        memset(statBuf.contents, 0, sizeof(AutoHdrStatHost));
        id<MTLBuffer> paramBuf = [dev newBufferWithLength:sizeof(AutoHdrParamsHost) options:MTLResourceStorageModeShared];
        AutoHdrParamsHost *pm = (AutoHdrParamsHost *)paramBuf.contents;
        pm->crop[0] = 0.0f; pm->crop[1] = 0.0f; pm->crop[2] = 1.0f; pm->crop[3] = 1.0f;
        pm->clamp_uv[0] = 0.5f / 480.0f; pm->clamp_uv[1] = 0.5f / 270.0f;
        pm->clamp_uv[2] = 479.5f / 480.0f; pm->clamp_uv[3] = 269.5f / 270.0f;
        pm->gw = 240u; pm->gh = 135u; pm->ml_stride = 256u;
        pm->flags = 1u | 4u | 8u;

        // Test shared MTLHeapTypePlacement aliasing for DRS fb_snap
        MTLTextureDescriptor *t1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:320 height:180 mipmapped:NO];
        t1.storageMode = MTLStorageModePrivate; t1.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        MTLTextureDescriptor *t2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:144 mipmapped:NO];
        t2.storageMode = MTLStorageModePrivate; t2.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        MTLSizeAndAlign sa = [dev heapTextureSizeAndAlignWithDescriptor:t1];
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate; hd.size = sa.size;
        id<MTLHeap> fbHeap = [dev newHeapWithDescriptor:hd];
        id<MTLTexture> s1 = [fbHeap newTextureWithDescriptor:t1 offset:0];
        id<MTLTexture> s2 = [fbHeap newTextureWithDescriptor:t2 offset:0];
        if (!s1 || !s2 || s1.width != 320 || s2.width != 256) { fprintf(stderr, "FAIL fb_snap placement heap\n"); return 1; }

        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:psoDown];
        [ce setTexture:srcSrgb atIndex:0];
        [ce setTexture:feat0 atIndex:1];
        [ce setTexture:boxTex atIndex:2];
        [ce setSamplerState:samp atIndex:0];
        [ce setBuffer:statBuf offset:0 atIndex:0];
        [ce setBuffer:paramBuf offset:0 atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake((240 + 15) / 16, (135 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [ce setComputePipelineState:psoSmooth];
        [ce setTexture:feat0 atIndex:0];
        [ce setTexture:gainRaw atIndex:1];
        [ce setTexture:gainPrev atIndex:2];
        [ce setTexture:gainCur atIndex:3];
        [ce setBuffer:paramBuf offset:0 atIndex:0];
        [ce setBuffer:statBuf offset:0 atIndex:1];
        [ce setBuffer:statBuf offset:0 atIndex:2];
        [ce dispatchThreadgroups:MTLSizeMake((240 + 15) / 16, (135 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.error) { fprintf(stderr, "FAIL GPU CB error: %s\n", cb.error.localizedDescription.UTF8String); return 1; }

        const AutoHdrStatHost *st = (const AutoHdrStatHost *)statBuf.contents;
        if (st->total_cnt != 240u * 135u) { fprintf(stderr, "FAIL total_cnt=%u\n", st->total_cnt); return 1; }
        printf("PASS W61 Darwin Metal + NEON harness (total_cnt=%u, max_gain_q10=%u)\n", st->total_cnt, st->max_gain_q10);
        return 0;
    }
}
"""


@unittest.skipUnless(sys.platform == "darwin", "Live Metal 4 & NEON harness tests run on macOS arm64")
class TestW61DarwinMetalAndNeon(unittest.TestCase):
    def test_present_metal_compile_and_live_metal_debug_layer(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w61_metal4_") as td:
            tdir = Path(td)
            air = tdir / "present.air"
            metallib = tdir / "present.metallib"
            c_air = subprocess.run(
                [
                    "xcrun",
                    "-sdk",
                    "macosx",
                    "metal",
                    "-std=metal4.1",
                    "-Wall",
                    "-Werror",
                    "-c",
                    str(PRESENT_METAL),
                    "-o",
                    str(air),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_air.returncode, 0, c_air.stdout + c_air.stderr)
            c_lib = subprocess.run(
                ["xcrun", "-sdk", "macosx", "metallib", str(air), "-o", str(metallib)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(c_lib.returncode, 0, c_lib.stdout + c_lib.stderr)

            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(DARWIN_HARNESS_M, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(REPO_ROOT / "dm" / "gfx" / "nvn"),
                    str(src),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "Metal",
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)

            env = dict(os.environ)
            env["MTL_DEBUG_LAYER"] = "1"
            run = subprocess.run([str(exe), str(metallib)], env=env, capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("PASS W61 Darwin Metal + NEON harness", run.stdout)


if __name__ == "__main__":
    unittest.main()
