#!/usr/bin/env python3
"""Wave 62 OOT Hotfix (W62-OOT-1) verification suite:
1. Full pool_mark_off twin prewarming (render + task/mesh) even with g_arch_bundle != nil
   and g_pbase preservation (PBASE_CAP=32768, conditional g_tu_low_flag drain in warm_finish).
2. Elimination of NVN_WP_U0 + mincore() mid-draw thrashing & synchronous res_commit() on
   'NVN queue replay' (preserving zero-cost CPU_NO_ACCESS pool_rw_safe diet).
3. Full 4-way NVMe flash page-in concurrency (pw_jobs() == PW_JOBS_DEF) & -2 fwire_q priority.
4. img_flag-agnostic, merged upgrade_learn shape matching for OOT DRS storage-image & atomic-alias
   targets created without NVN_TEXTURE_FLAGS_IMAGE.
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
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
THIS_FILE = Path(__file__).resolve()

OWNED_FILES = [
    NVN_MTL_M,
    REPO_ROOT / "dm" / "tools" / "tests" / "test_w60_metal4_tbdr_pso_and_residency.py",
    REPO_ROOT / "dm" / "tools" / "tests" / "test_w61_metal4_present_drs_and_memoryless.py",
    REPO_ROOT / "dm" / "tools" / "tests" / "test_w62_metal4_parallel_rec_lossy_promote_and_live_scale.py",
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


class TestW62OotHotfixStatic(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for path in OWNED_FILES:
            raw = path.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {path}")

    def test_env_switches_and_dmsh_chain_unchanged(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        c = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "gfx" / "tools" / "dmsh_chain.py")],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn(f'"{c.stdout.strip()}"', (REPO_ROOT / "dm" / "gfx" / "nvn" / "dmsh_chain.h").read_text(encoding="utf-8"))

    def test_pso_twins_and_pbase_preservation(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("enum { PBASE_CAP = 32768 };", mtl)
        wt = _extract_fn(mtl, "static void warm_task_(WarmTask *t)")
        self.assertIn("pm_twins_on()", wt)
        self.assertNotIn("!g_arch_bundle", wt)
        wf = _extract_fn(mtl, "static void warm_finish(void)")
        self.assertIn("if (atomic_load_explicit(&g_tu_low_flag, memory_order_relaxed)) pbase_drain_all();", wf)

    def test_u0_mincore_and_async_commit_guards(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        gm = _extract_fn(mtl, "static id<MTLBuffer> gmem_map_at(int current)")
        self.assertIn("pool_rw_safe && !p->n_other && !p->n_tex_reads", gm)
        self.assertIn("p->u0_rewires < 2 && g_u0_rewired < 64 && g_npool <= 8192", gm)
        ea = _extract_fn(mtl, "static int encode_args_(")
        self.assertIn("gmem_u0_release_all_holds();", ea)
        self.assertNotIn("if (!gml_log_stable_ready()) gmem_u0_release_all_holds();", ea)
        self.assertIn("if (g_u0_rewired >= 64 || g_npool > 8192)", ea)
        self.assertIn("if (u0_sync) res_commit_soon(1, 0);", ea)
        self.assertNotIn("if (u0_sync) res_commit();", ea)

    def test_prewire_qd_and_fwire_priority(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        pj = _extract_fn(mtl, "static int pw_jobs(void)")
        self.assertIn("PW_JOBS_DEF", pj)
        self.assertNotIn("mtl_is_2p_ios() ? 2", pj)
        fq = _extract_fn(mtl, "static dispatch_queue_t fwire_q(void)")
        self.assertIn("QOS_CLASS_USER_INITIATED, -2", fq)

    def test_image_prepare_preserves_creation_img_flag(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        uq = _extract_fn(mtl, "static int upgrade_learn_query(")
        un = _extract_fn(mtl, "static void upgrade_learn_note(")
        ip = _extract_fn(mtl, "static void image_prepare_(")
        self.assertIn("e->img_flag == img_flag", uq)
        self.assertIn("e->img_flag == img_flag", un)
        self.assertIn("const tex_t orig = g_treg[tid].t;", ip)
        self.assertIn("lossy_img_note(&orig);", ip)
        self.assertIn("const tex_t orig2 = g_treg[tid].t;", ip)
        self.assertIn("lossy_img_note(&orig2);", ip)
        self.assertIn("tex_upgrade(&orig2,", ip)


DARWIN_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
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

static void test_oot_drs_img_flag_mismatch_zero_upgrade(void) {
    // Reset learned rings for deterministic test
    os_unfair_lock_lock(&g_lossy_img_lk);
    g_lossy_img_n = g_lossy_img_at = 0;
    g_upgrade_shape_n = g_upgrade_shape_at = 0;
    os_unfair_lock_unlock(&g_lossy_img_lk);

    pool_t p = { .magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE };

    // 1) Non-atomic RG16Float (Metal format 63 / NVN_FORMAT_RG16F) created WITHOUT NVN_TEXTURE_FLAGS_IMAGE
    // OOT steps: 360x203 -> 342x192 -> 320x180 -> 214x120
    const uint32_t rg_sizes[4][2] = { {360, 203}, {342, 192}, {320, 180}, {214, 120} };
    for (int i = 0; i < 4; i++) {
        tex_t t = {0};
        t.magic = MAGIC('T', 'E', 'X', 0);
        t.serial = 629001u + (uint64_t)i;
        t.pool = &p;
        t.off = (int64_t)(0x100000 + i * 0x100000);
        // Deliberately NO NVN_TEXTURE_FLAGS_IMAGE (img_flag == 0), matching OOT RegisterTexture!
        t.d = (nvn_texdesc){
            .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RG16F,
            .width = rg_sizes[i][0], .height = rg_sizes[i][1], .depth = 1, .levels = 1, .samples = 1,
            .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE
        };
        mtl_sub_begin();
        id<MTLTexture> mt = tex_mtl(&t);
        if (i < 2) {
            CHECK("rg16f: initial step created", mt != nil);
            // Simulate fixed image_prepare_(): keep orig creation-time flags for lossy_img_note / tex_upgrade
            const tex_t orig = t;
            tex_t image = orig;
            image.d.flags |= NVN_TEXTURE_FLAGS_IMAGE;
            lossy_img_note(&orig);
            if (!(mt.usage & MTLTextureUsageShaderWrite)) {
                id<MTLTexture> up = tex_upgrade(&orig, mt, img_usage(&image, mt.pixelFormat), mt.pixelFormat);
                CHECK("rg16f: initial upgrade succeeded", up != nil && (up.usage & MTLTextureUsageShaderWrite) != 0);
            }
        } else {
            CHECK("rg16f: DRS step 3+ created with ShaderWrite directly (0 upgrades)", mt != nil && (mt.usage & MTLTextureUsageShaderWrite) != 0);
        }
        mtl_sub_commit();
        mtl_drain();
    }

    // 2) Atomic alias RGBA8Unorm -> R32Uint (format 70 -> 53) created WITHOUT NVN_TEXTURE_FLAGS_IMAGE
    // OOT steps: 1440x810 -> 1366x768 -> 1280x720 -> 854x480
    const uint32_t at_sizes[4][2] = { {1440, 810}, {1366, 768}, {1280, 720}, {854, 480} };
    for (int i = 0; i < 4; i++) {
        tex_t t = {0};
        t.magic = MAGIC('T', 'E', 'X', 0);
        t.serial = 629101u + (uint64_t)i;
        t.pool = &p;
        t.off = (int64_t)(0x1000000 + i * 0x800000);
        t.d = (nvn_texdesc){
            .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8,
            .width = at_sizes[i][0], .height = at_sizes[i][1], .depth = 1, .levels = 1, .samples = 1,
            .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE
        };
        mtl_sub_begin();
        id<MTLTexture> mt = tex_mtl(&t);
        if (i < 2) {
            CHECK("atomic: initial step created", mt != nil);
            const tex_t orig = t;
            tex_t image = orig;
            image.d.flags |= NVN_TEXTURE_FLAGS_IMAGE;
            lossy_img_note(&orig);
            id<MTLTexture> base = mt; while (base.parentTexture) base = base.parentTexture;
            if (!pf_r32i(base.pixelFormat)) {
                id<MTLTexture> up = tex_upgrade(&orig, base, img_usage(&image, base.pixelFormat) | MTLTextureUsageShaderAtomic, MTLPixelFormatR32Uint);
                id<MTLTexture> up_base = up; while (up_base.parentTexture) up_base = up_base.parentTexture;
                CHECK("atomic: initial upgrade created R32Uint backing", up != nil && up_base.pixelFormat == MTLPixelFormatR32Uint);
            }
        } else {
            id<MTLTexture> base = mt; while (base.parentTexture) base = base.parentTexture;
            CHECK("atomic: DRS step 3+ pre-created NvAtomicRaw R32Uint backing directly (0 upgrades)",
                  mt != nil && mt.pixelFormat == MTLPixelFormatRGBA8Unorm &&
                  base != mt && base.pixelFormat == MTLPixelFormatR32Uint &&
                  (base.usage & MTLTextureUsageShaderWrite) != 0 &&
                  objc_getAssociatedObject(mt, &g_atomic_raw_key) != nil);
        }
        mtl_sub_commit();
        mtl_drain();
    }

    // 3) Verify unrelated 16:9 RGBA16F PixelFormatView (img_flag=0) and IMAGE ShaderWrite (img_flag=1) upgrades
    //    do NOT collide and keep subsequent 16:9 RGBA16F targets 50% lossy under DM_NVN_LOSSY=1.
    setenv("DM_NVN_LOSSY", "1", 1);
    atomic_store(&g_lossy_read_ns, 0);
    atomic_store(&g_lossy_mode, -1);
    tex_t pfv_t = {0}, img_t = {0}, lsy_t = {0};
    pfv_t.magic = img_t.magic = lsy_t.magic = MAGIC('T', 'E', 'X', 0);
    pfv_t.serial = 629201u; img_t.serial = 629202u; lsy_t.serial = 629203u;
    pfv_t.pool = img_t.pool = lsy_t.pool = &p;
    pfv_t.off = 0x5000000; img_t.off = 0x6000000; lsy_t.off = 0x7000000;
    pfv_t.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1920, .height = 1080, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE };
    img_t.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1440, .height = 810, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE };
    lsy_t.d = (nvn_texdesc){ .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 1280, .height = 720, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE };
    mtl_sub_begin();
    id<MTLTexture> mp = tex_mtl(&pfv_t);
    if (mp) (void)tex_upgrade_pfv(&pfv_t, mp, MTLPixelFormatRGBA16Uint);
    id<MTLTexture> mi = tex_mtl(&img_t);
    lossy_img_note(&img_t);
    if (mi) (void)tex_upgrade(&img_t, mi, MTLTextureUsageShaderWrite, mi.pixelFormat);
    id<MTLTexture> ml = tex_mtl(&lsy_t);
    CHECK("lossy: unrelated PFV + IMAGE upgrades do not disable lossy on subsequent 16:9 RGBA16F RT",
          ml != nil && ml.compressionType == MTLTextureCompressionTypeLossy);
    mtl_sub_commit();
    mtl_drain();
}

static void test_constants_and_u0_release(void) {
    CHECK("pw_jobs: defaults to 4 (PW_JOBS_DEF)", pw_jobs() == 4);
    CHECK("pbase: PBASE_CAP == 32768", PBASE_CAP == 32768);
    gmem_u0_release_all_holds();
    CHECK("u0: gmem_u0_release_all_holds runs cleanly", 1);
}

int main(void) { @autoreleasepool {
    mtl_init();
    test_constants_and_u0_release();
    test_oot_drs_img_flag_mismatch_zero_upgrade();
    printf("w62_oot_hotfix_harness: %d passed, %d failed\n", g_pass_cnt, g_fail_cnt);
    return g_fail_cnt != 0;
}}
"""


@unittest.skipUnless(sys.platform == "darwin", "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW62OotHotfixDarwin(unittest.TestCase):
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

        with tempfile.TemporaryDirectory(prefix="w62_oot_fix_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w62_oot_harness.m"
            exe = td_path / "t_w62_oot_harness"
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
