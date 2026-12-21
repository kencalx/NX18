#!/usr/bin/env python3
"""Wave 60 Track 3 (W60-3) verification suite:
Metal 4 TBDR In-Tile Feedback (DM_NVN_FB_TILE_EARLY), Shared 64 KiB COW Sparse
Depth Clear, Lossy Compression Threshold Alignment & Untouched-Depth PCM,
g_gml-Scoped U0 Pool Diet, Zero-Hitch Task/Mesh PSO & AGX Variant Limit &
pool_walk Diet, and HEAT_RE Effects Step-Aside.

Cross-platform static & Python unit checks run on Windows, Linux, and macOS.
Live Metal 4 (MTL_DEBUG_LAYER=1) ObjC harness runs on Apple Silicon macOS.
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"
ENV_SWITCHES_PY = REPO_ROOT / "dm" / "tools" / "env_switches.py"
DMSH_CHAIN_PY = GFX_TOOLS_DIR / "dmsh_chain.py"
PSO_OFFLINE_PY = GFX_TOOLS_DIR / "pso_offline.py"
LINE128_PY = HOST_DIR / "tests" / "line128.py"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_GEOMETRY_INC = NVN_DIR / "nvn_geometry.inc"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES: tuple[Path, ...] = (
    NVN_MTL_M,
    NVN_GEOMETRY_INC,
    PSO_OFFLINE_PY,
    THIS_TEST,
)

C_OWNED_FILES: tuple[Path, ...] = (
    NVN_MTL_M,
    NVN_GEOMETRY_INC,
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


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _fake_metallib(entries: list[str]) -> bytes:
    """Minimal MTLB header accepted by pso_offline.constants()."""
    def _tag(name: bytes, payload: bytes) -> bytes:
        return name + struct.pack("<H", len(payload)) + payload

    fn_chunks = []
    pub_chunks = []
    for e in entries:
        body = _tag(b"NAME", e.encode("ascii") + b"\0") + b"ENDT"
        fn_chunks.append(struct.pack("<I", len(body) + 4) + body)
        pbody = b"ENDT"
        pub_chunks.append(struct.pack("<I", len(pbody)) + pbody)

    fn_blob = struct.pack("<I", len(entries)) + b"".join(fn_chunks)
    pub_blob = b"".join(pub_chunks)
    fo = 0x60
    po = fo + len(fn_blob)
    hdr = bytearray(fo)
    hdr[0:4] = b"MTLB"
    struct.pack_into("<QQQQ", hdr, 0x18, fo, len(fn_blob), po, len(pub_blob))
    return bytes(hdr) + fn_blob + pub_blob


DARWIN_HARNESS_M = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/QuartzCore.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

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

static float read_depth32_px(id<MTLTexture> tex, NSUInteger x, NSUInteger y) {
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
    float val = 0.0f;
    memcpy(&val, rb.contents, sizeof(val));
    return val;
}

static void test_cow_sparse_depth_clear(void) {
    g_lz_on = 1;
    tex_t td = {0};
    td.magic = MAGIC('T', 'E', 'X', 0);
    td.serial = 600001;
    td.d = (nvn_texdesc){
        .target = NVN_TEXTURE_TARGET_2D,
        .format = NVN_FORMAT_DEPTH32F,
        .width = 4096,
        .height = 4096,
        .depth = 1,
        .levels = 1,
        .samples = 1,
        .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE,
    };
    MTLTextureDescriptor *desc = tex_desc(&td, 0);
    id<MTLTexture> tex = lz_make(&td, desc);
    if (!tex) {
        printf("[INFO] placement sparse depth unsupported on this GPU; skipping COW GPU check\n");
        return;
    }
    id<MTLTexture> root = nil;
    NvLazy *z = lz_of(tex, &root);
    CHECK("cow: lazy texture created with 0 tiles", z != nil && root == tex && z->nmap == 0 && z->cow_n == 0);
    uint32_t total = z->nx * z->ny;
    uint64_t whole0 = atomic_load(&g_lz_whole);
    uint64_t cow0 = g_lz_cow_clears;

    int ok = lz_cow_clear_one(&td, tex);
    CHECK("cow: full clear to 1.0f succeeds via COW", ok == 1);
    CHECK("cow: zero lz_whole promotion on clear to 1.0f", atomic_load(&g_lz_whole) == whole0);
    CHECK("cow: g_lz_cow_clears incremented", g_lz_cow_clears == cow0 + 1);
    CHECK("cow: 0 private tiles, all tiles mapped to shared 64 KiB 1.0f heap", z->nmap == 0 && z->cow_n == total);
    CHECK("cow: shared Depth32Float heap is 64 KiB", g_lz_one_heap[1] != nil && g_lz_one_heap[1].size == SP_TILE);

    float p0 = read_depth32_px(tex, 0, 0);
    float p1 = read_depth32_px(tex, 4095, 4095);
    CHECK("cow: corner pixels read 1.0f after COW clear", fabsf(p0 - 1.0f) < 1e-5f && fabsf(p1 - 1.0f) < 1e-5f);

    // Repeat clear to 1.0f is a zero-cost no-op
    uint64_t cow1 = g_lz_cow_clears;
    CHECK("cow: repeat clear to 1.0f succeeds", lz_cow_clear_one(&td, tex) == 1 && g_lz_cow_clears == cow1 + 1 && z->nmap == 0 && z->cow_n == total);

    // Sub-rect COW write maps ONLY tile (0, 0) privately and initializes it to 1.0f
    uint64_t cow_tiles0 = g_lz_cow_tiles;
    lz_map(z, tex, 0, 0, 16, 16, "w60 cow sub-rect");
    CHECK("cow: sub-rect promoted exactly 1 private tile", z->nmap == 1 && z->cow_n == total - 1);
    CHECK("cow: tile (0,0) cleared tile_shared_one bit", !lz_tile_is_one(z, 0) && lz_tile_is_one(z, 1));
    CHECK("cow: g_lz_cow_tiles incremented", g_lz_cow_tiles == cow_tiles0 + 1);
    float p_priv = read_depth32_px(tex, 8, 8);
    float p_rem = read_depth32_px(tex, 512, 512);
    CHECK("cow: promoted tile retains 1.0f and unpromoted tile retains 1.0f", fabsf(p_priv - 1.0f) < 1e-5f && fabsf(p_rem - 1.0f) < 1e-5f);

    // Clear to 0.0f unmaps COW tiles back to 0.0f
    lz_cow_unmap_zero(z, tex);
    CHECK("cow: clear to 0.0f unmaps all COW tiles", z->cow_n == 0);
    float p_zero = read_depth32_px(tex, 512, 512);
    CHECK("cow: unmapped tile reads 0.0f after unmap", fabsf(p_zero) < 1e-5f);

    res_remove(tex);
    res_commit();
}

static void test_pbase_cap_and_drain(void) {
    pbase_drain_all();
    uint64_t drains0 = g_pbase_drains, ev0 = g_pbase_evicted;
    os_unfair_lock_lock(&g_pbase_lock);
    for (uint32_t i = 0; i < 16; i++) {
        pbase_key bk; memset(&bk, 0, sizeof bk);
        bk.vf = (void *)(uintptr_t)(0x1000u + i);
        hm_put_id(&g_pbase, &bk, [NSObject new]);
    }
    uint32_t before = g_pbase.n;
    os_unfair_lock_unlock(&g_pbase_lock);
    CHECK("pbase: inserted 16 entries", before == 16);
    uint32_t drained = pbase_drain_all();
    CHECK("pbase: pbase_drain_all cleared all entries", drained == 16 && g_pbase.n == 0);
    CHECK("pbase: drain stats updated", g_pbase_drains == drains0 + 1 && g_pbase_evicted == ev0 + 16);
    CHECK("pbase: cap constant is 32768", PBASE_CAP == 32768);
}

static void test_lossy_and_pcm_untouched_depth(void) {
    CHECK("lossy: lossy_pcm_min_px defaults to LOSSY_MIN_PX (65536)", lossy_pcm_min_px() == 65536);

    memset(&S, 0, sizeof S);
    memset(&R, 0, sizeof R);
    tex_t dtex = {0};
    dtex.magic = MAGIC('T', 'E', 'X', 0);
    dtex.serial = 600002;
    dtex.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_DEPTH32F, .width = 256, .height = 256, .depth = 1, .levels = 1, .samples = 1};
    R.rt.depth = &dtex;
    S.ds.dt = 1; S.ds.dw = 0; S.ds.df = NVN_DEPTH_FUNC_ALWAYS; S.ds.st = 0; S.dbnd.on = 0; S.depth_clamp = 0;
    int hd = 0, hs = 0;
    CHECK("pcm: ALWAYS + !dw + !st + !dbnd + !depth_clamp is ds_untouched", pcm_ds_untouched(&hd, &hs) == 1 && hd == 1 && hs == 0);
    S.ds.dw = 1;
    CHECK("pcm: dw=1 is not ds_untouched", pcm_ds_untouched(&hd, &hs) == 0);
    S.ds.dw = 0; S.depth_clamp = 1;
    CHECK("pcm: depth_clamp=1 is not ds_untouched", pcm_ds_untouched(&hd, &hs) == 0);
    S.depth_clamp = 0; S.dbnd.on = 1;
    CHECK("pcm: dbnd=1 is not ds_untouched", pcm_ds_untouched(&hd, &hs) == 0);
    S.dbnd.on = 0; S.ds.df = NVN_DEPTH_FUNC_LESS;
    CHECK("pcm: df=LESS is not ds_untouched", pcm_ds_untouched(&hd, &hs) == 0);
    R.rt.depth = NULL;
}

static void test_pool_walk_budget_and_gml_scope(void) {
    CHECK("pool_walk: POOL_WALK_UNSEEN_NS is 1.5 ms", POOL_WALK_UNSEEN_NS == 1500000ull);
    CHECK("pra_on: defaults to 1", pra_on() == 1);

    size_t sz = 65536;
    uint8_t *mem = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK("pool_walk: mmap ok", mem != MAP_FAILED);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem, .size = sz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    mtl_pool_add(mem, sz);
    tex_t tx = {0};
    tx.magic = MAGIC('T', 'E', 'X', 0); tx.has_layout = 1; tx.serial = 600009; tx.pool = &pool; tx.off = 0; tx.mem = mem;
    tx.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&tx.d, &tx.L);
    mtl_reg_tex(77, &tx, NULL);

    rmu_lock();
    g_walk_unseen_sub = g_sub_serial;
    g_walk_unseen_ns = POOL_WALK_UNSEEN_NS;
    uint64_t cap0 = g_walk_unseen_capped;
    int gone = 0, left = 0, left_req = 0, dead = 0; uint64_t trans = 0;
    (void)pool_entry(0, MTLTextureType2D, 77, UINT64_MAX, &gone, &left, &left_req, &trans, &dead);
    os_unfair_lock_unlock(&g_rmu);
    CHECK("pool_walk: unseen upload deferred once 1.5 ms budget spent", g_walk_unseen_capped == cap0 + 1 && left == 1);

    mtl_reg_tex(77, NULL, NULL);
    mtl_pool_del(mem);
    munmap(mem, sz);

    // g_gml-scoped overlap checks
    pthread_mutex_lock(&g_gml_mu);
    int saved_n = g_gml_n, saved_st = g_gml_stable, saved_ov = g_gml_over;
    g_gml_lo[0] = 0x100000000ull; g_gml_hi[0] = 0x100200000ull;
    __atomic_store_n(&g_gml_n, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&g_gml_over, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&g_gml_stable, GML_LOG_OFF_STABLE, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_gml_mu);
    CHECK("gml: stable ready once g_gml_stable >= GML_LOG_OFF_STABLE", gml_log_stable_ready() == 1);
    CHECK("gml: writer range overlaps", gml_overlaps(0x100010000ull, 0x100020000ull) == 1);
    CHECK("gml: non-writer U0 range does not overlap", gml_overlaps(0x200000000ull, 0x200400000ull) == 0);

    // Regression: after g_gml_stable >= GML_LOG_OFF_STABLE, a new CPU_NO_ACCESS pool skipped by g_u0_cna_skipped
    // must wake up, bump gmem_pgen, and enter gmem_map_at(1) once gmem_discover_ptr() discovers a raw pointer into it.
    {
        int saved_rw = g_gmem_rw_seen;
        g_gmem_rw_seen = 1;
        size_t csz = 65536;
        uint8_t *cmem = mmap(NULL, csz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK("gmem_discover_cna: mmap ok", cmem != MAP_FAILED);
        mtl_pool_add_flags(cmem, csz, NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED);
        mtl_pool_addressed_k(cmem, csz, AK_POOL);
        id<MTLBuffer> map0 = gmem_map_at(1);
        int found0 = 0;
        const uint8_t *t0 = (const uint8_t *)map0.contents;
        for (int k = 1; k < DMSH_GMEM_MAP_ENTRIES; k++) {
            uint64_t lo, hi;
            memcpy(&lo, t0 + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof lo);
            memcpy(&hi, t0 + (size_t)k * DMSH_GMEM_MAP_ENTRY + 8, sizeof hi);
            if (lo == ~0ull) break;
            if (lo <= (uintptr_t)cmem && hi >= (uintptr_t)cmem + csz) found0 = 1;
        }
        CHECK("gmem_discover_cna: untouched CPU_NO_ACCESS AK_POOL skipped while gml stable", found0 == 0);
        uint64_t pgen0 = gmem_gen_now();
        gmem_discover_ptr((uint64_t)(uintptr_t)cmem + 64);
        CHECK("gmem_discover_cna: gmem_discover_ptr bumps gmem_pgen for skipped CPU_NO_ACCESS pool", gmem_gen_now() != pgen0);
        id<MTLBuffer> map1 = gmem_map_at(1);
        int found1 = 0;
        const uint8_t *t1 = (const uint8_t *)map1.contents;
        for (int k = 1; k < DMSH_GMEM_MAP_ENTRIES; k++) {
            uint64_t lo, hi;
            memcpy(&lo, t1 + (size_t)k * DMSH_GMEM_MAP_ENTRY, sizeof lo);
            memcpy(&hi, t1 + (size_t)k * DMSH_GMEM_MAP_ENTRY + 8, sizeof hi);
            if (lo == ~0ull) break;
            if (lo <= (uintptr_t)cmem && hi >= (uintptr_t)cmem + csz) found1 = 1;
        }
        CHECK("gmem_discover_cna: discovered CPU_NO_ACCESS pool enters gmem_map_at(1)", found1 == 1);
        mtl_pool_del(cmem);
        munmap(cmem, csz);
        g_gmem_rw_seen = saved_rw;
    }

    pthread_mutex_lock(&g_gml_mu);
    __atomic_store_n(&g_gml_n, saved_n, __ATOMIC_RELEASE);
    __atomic_store_n(&g_gml_stable, saved_st, __ATOMIC_RELEASE);
    __atomic_store_n(&g_gml_over, saved_ov, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&g_gml_mu);
}

int main(void) { @autoreleasepool {
    mtl_init();
    test_cow_sparse_depth_clear();
    test_pbase_cap_and_drain();
    test_lossy_and_pcm_untouched_depth();
    test_pool_walk_budget_and_gml_scope();
    printf("w60_metal4_harness: %d passed, %d failed\n", g_pass_cnt, g_fail_cnt);
    return g_fail_cnt != 0;
}}
'''


class TestW60Metal4TbdrPsoAndResidencyStatic(unittest.TestCase):
    def test_pure_lf_line_endings_on_owned_files(self) -> None:
        for path in OWNED_FILES:
            raw = path.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {path}")

    def test_dmsh_chain_unchanged(self) -> None:
        res = subprocess.run([sys.executable, str(DMSH_CHAIN_PY)], capture_output=True, text=True, check=True)
        self.assertEqual(res.stdout.strip(), "6b8c62efd9c9")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        res = subprocess.run([sys.executable, str(ENV_SWITCHES_PY), "--check"], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")
        diff = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "diff", "HEAD", "--", *(str(p) for p in C_OWNED_FILES)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        pat = re.compile(r'getenv\s*\(\s*"(DM_[A-Z0-9_]+)"\s*\)')
        added = "\n".join(ln[1:] for ln in diff.splitlines() if ln.startswith("+") and not ln.startswith("+++"))
        removed = "\n".join(ln[1:] for ln in diff.splitlines() if ln.startswith("-") and not ln.startswith("---"))
        self.assertEqual(set(pat.findall(added)) - set(pat.findall(removed)), set())

    def test_line128_no_new_unpadded_shared_globals(self) -> None:
        line128 = _load_module("line128_w60", LINE128_PY)
        diff = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "diff", "HEAD", "--", *(str(p) for p in C_OWNED_FILES)],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        offenders: list[str] = []
        for raw_ln in diff.splitlines():
            if not raw_ln.startswith("+") or raw_ln.startswith("+++"):
                continue
            clean = line128._strip_comments(raw_ln[1:]).rstrip()
            if line128.SHARED_LINE.match(clean):
                offenders.append(clean)
        self.assertEqual(offenders, [], f"Unpadded shared global(s) added: {offenders}")

    def test_fb_tile_early_enabled_on_ios(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fn = _extract_fn(mtl, "static int fb_early_on(void)")
        self.assertNotIn("!TARGET_OS_IPHONE", fn)
        self.assertIn("DM_NVN_FB_TILE_EARLY", fn)
        self.assertIn("atoi(e) != 0", fn)

    def test_lossy_threshold_and_untouched_depth_pcm(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        lossy_fn = _extract_fn(mtl, "static NSUInteger lossy_pcm_min_px(void)")
        self.assertIn("LOSSY_MIN_PX", lossy_fn)
        self.assertNotIn("512L * 384L", lossy_fn)

        ds_fn = _extract_fn(mtl, "static int pcm_ds_untouched(")
        self.assertIn("NVN_DEPTH_FUNC_ALWAYS", ds_fn)
        self.assertIn("!S.ds.dw", ds_fn)
        self.assertIn("!stencil_writes", ds_fn)
        self.assertIn("S.dbnd.on", ds_fn)
        self.assertIn("!S.depth_clamp", ds_fn)

        plan_fn = _extract_fn(mtl, "static int pcm_plan(")
        self.assertIn("pcm_ds_untouched(", plan_fn)
        self.assertIn("ds_untouched", plan_fn)

        run_fn = _extract_fn(mtl, "static int pcm_run(")
        self.assertIn("pcm_ds_untouched(", run_fn)
        self.assertIn("tw = MIN(tw, dzw); th = MIN(th, dzh);", run_fn)

    def test_cow_shared_64k_sparse_depth_clear(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("uint64_t *tile_shared_one;", mtl)
        self.assertIn("g_lz_one_heap[2]", mtl)

        heap_fn = _extract_fn(mtl, "static id<MTLHeap> lz_one_heap(")
        self.assertIn("hd.size = SP_TILE;", heap_fn)
        self.assertIn("MTLLoadActionClear", heap_fn)
        self.assertIn("clearDepth = 1.0;", heap_fn)
        self.assertIn("MTLStoreActionStore", heap_fn)
        self.assertIn("res_add(h);", heap_fn)
        self.assertIn("once_end(o, re);", heap_fn)

        cow_fn = _extract_fn(mtl, "static int lz_cow_clear_one(")
        self.assertIn("lz_one_heap(", cow_fn)
        self.assertIn("lz_tile_set_one(", cow_fn)
        self.assertIn("updateTextureMappings:root heap:oh", cow_fn)

        map_fn = _extract_fn(mtl, "static void lz_map(")
        self.assertIn("lz_tile_is_one(z, idx)", map_fn)
        self.assertIn("lz_tile_clr_one(z, idx)", map_fn)
        self.assertIn("lz_one_depth_buf(", map_fn)

        rp_fn = _extract_fn(mtl, "static id<MTL4RenderCommandEncoder> rp_begin_ex_(")
        self.assertIn("lz_cow_clear_one(", rp_fn)
        self.assertIn("lz_cow_unmap_zero(", rp_fn)
        self.assertIn("lz_whole(", rp_fn)

    def test_gml_scoped_u0_pool_diet(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("gmem_rw_touched", mtl)
        gmem_fn = _extract_fn(mtl, "static id<MTLBuffer> gmem_map_at(int current)")
        self.assertIn(
            "int pool_rw_safe = !g_gmem_rw_seen || (gml_log_stable_ready() && !gml_overlaps(p->lo, p->hi) && !p->gmem_rw_touched);",
            gmem_fn,
        )
        self.assertIn("NVN_WP_U0", gmem_fn)
        self.assertIn("mincore(", gmem_fn)
        ov_fn = _extract_fn(mtl, "static int gml_overlaps(")
        self.assertIn("__ATOMIC_ACQUIRE", ov_fn)

    def test_task_mesh_pso_async_and_agx_pbase_and_pool_walk_and_heat_fx(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        geo = NVN_GEOMETRY_INC.read_text(encoding="utf-8")

        # Task/Mesh lookahead + async non-blocking gameplay compile
        pred_fn = _extract_fn(mtl, "static void pso_predict_rest_(void)")
        self.assertIn("DM_PRIM_MESH_TASKS", pred_fn)
        self.assertIn("mtk_pend_kick(", pred_fn)

        mtk_fn = _extract_fn(geo, "static id<MTLRenderPipelineState> mtk_pso(")
        self.assertIn("g_present_n >= 2 && !mtl_capture_active() && !g_sync_pso", mtk_fn)
        self.assertIn("mtk_pend_enqueue(", mtk_fn)
        self.assertIn("mtk_pend_poll(", mtk_fn)
        self.assertIn("dm_gov_note_pso_compile(", mtk_fn)

        # g_pbase cap & drain; NEVER evict g_pso or g_pso_hy
        self.assertIn("enum { PBASE_CAP = 32768 };", mtl)
        drain_fn = _extract_fn(mtl, "static uint32_t pbase_drain_all(void)")
        self.assertIn("os_unfair_lock_lock(&g_pbase_lock);", drain_fn)
        self.assertIn("nvn_hm_clear(&g_pbase, hm_rel);", drain_fn)
        self.assertNotIn("g_pso,", drain_fn)
        self.assertNotIn("g_pso_hy", drain_fn)

        warm_fin = _extract_fn(mtl, "static void warm_finish(void)")
        self.assertIn("pbase_drain_all();", warm_fin)
        self.assertIn("g_tu_low_flag", warm_fin)
        trim_fn = _extract_fn(mtl, "static uint64_t mtl_trim_at(int level, uint64_t fence)")
        self.assertIn("pbase_drain_all();", trim_fn)
        self.assertNotIn("pso_tab_clear(&g_pso)", trim_fn)
        self.assertNotIn("pso_tab_clear(&g_pso_hy)", trim_fn)

        warm_task = _extract_fn(mtl, "static void warm_task_(WarmTask *t)")
        self.assertIn("pm_twins_on()", warm_task)
        self.assertNotIn("!g_arch_bundle", warm_task)

        # pool_walk optimizations
        fin_fn = _extract_fn(mtl, "static uint32_t pool_finalize_locked(")
        self.assertNotIn("ser_bump_bare(EPR_EVICT)", fin_fn)
        self.assertIn("ser_note(0);", fin_fn)

        md_fn = _extract_fn(mtl, "static void md_whole(")
        self.assertNotIn("ser_bump_bare(EPR_MIPDROP)", md_fn)
        self.assertIn("ser_note(", md_fn)

        pw_fn = _extract_fn(mtl, "static uint64_t pool_walk(")
        self.assertIn("g_sparse_treg_ids", pw_fn)
        self.assertIn("g_walk_unseen_ns = 0;", pw_fn)

        pe_fn = _extract_fn(mtl, "static uint64_t pool_entry(")
        self.assertIn("POOL_WALK_UNSEEN_NS", pe_fn)
        self.assertIn("g_walk_unseen_capped++", pe_fn)

        pra_fn = _extract_fn(mtl, "static int pra_on(void)")
        self.assertIn("atoi(e) == 0", pra_fn)

        # HEAT_RE dm_heat_fx_off weak hook in present_encode_m4_ex
        self.assertIn("__attribute__((weak)) int dm_heat_fx_off(void);", mtl)
        pres_fn = _extract_fn(mtl, "static int present_encode_m4_ex(")
        self.assertIn("int heat_fx_off = live && dm_heat_fx_off && dm_heat_fx_off();", pres_fn)
        self.assertIn("float sharp = heat_fx_off ? 0.0f : present_sharpen(", pres_fn)

    def test_pso_offline_mesh_nop_fallback(self) -> None:
        po = _load_module("pso_offline_w60", PSO_OFFLINE_PY)
        self.assertEqual(po.MESH_NOP_LIB, "host_mesh_nop")
        self.assertEqual(po.MESH_NOP_ENTRY, "dm_mesh_nop")
        self.assertEqual(po.HOST_MSL[po.MESH_NOP_LIB], "mesh_nop.metal")

        chain = "11bca9517dae"
        # Build synthetic depth-only M-row skey (vs='m_b', fs='', vs_stage=4)
        buf = bytearray(po.SKEY)
        buf[0:3] = b"m_b"
        buf[48] = 4  # vs_stage = mesh
        buf[49] = 0
        struct.pack_into("<I", buf, po.KEY + 48, po.D32)  # dfmt = Depth32Float
        struct.pack_into("<I", buf, po.KEY + 56, 1)  # samples = 1
        skey_hex = buf.hex()

        with tempfile.TemporaryDirectory(prefix="w60_pso_") as td:
            d = Path(td)
            (d / "t_b.json").write_text(
                json.dumps({"chain": chain, "entry": "main0", "mesh_stage": {"kind": "ts", "threads": 32, "payload": 32}}),
                encoding="utf-8",
                newline="\n",
            )
            (d / "m_b.json").write_text(
                json.dumps({"chain": chain, "entry": "main0", "entry_z": "main0_z", "mesh_stage": {"kind": "ms", "threads": 64, "task": True}}),
                encoding="utf-8",
                newline="\n",
            )
            (d / "t_b.metallib").write_bytes(_fake_metallib(["main0"]))
            (d / "m_b.metallib").write_bytes(_fake_metallib(["main0", "main0_z"]))

            rows = [("t_b", skey_hex)]
            # Default allow_mesh_nop=False preserves legacy test_pso_offline.py behavior
            pipes_off, left_off = po.plan_mesh(d, chain, rows, True)
            self.assertEqual(pipes_off, [])
            self.assertEqual(left_off["no pixel shader"], 1)

            # allow_mesh_nop=True lowers depth-only M-row using host_mesh_nop / dm_mesh_nop
            pipes_on, left_on = po.plan_mesh(d, chain, rows, True, allow_mesh_nop=True)
            self.assertEqual(left_on["no pixel shader"], 0)
            self.assertEqual(len(pipes_on), 1)
            self.assertEqual(pipes_on[0].frag, (po.MESH_NOP_LIB, po.MESH_NOP_ENTRY))
            self.assertEqual(pipes_on[0].obj, ("t_b", "main0"))
            self.assertEqual(pipes_on[0].mesh, ("m_b", "main0_z"))

            # Script generation emits host_mesh_nop library and mesh descriptor cleanly
            po.HOST_LIBS[po.MESH_NOP_LIB] = str(d / "host_mesh_nop.metallib")
            (d / "host_mesh_nop.metallib").write_bytes(_fake_metallib([po.MESH_NOP_ENTRY]))
            try:
                cfg = po.script(d, [], pipes_on)
            finally:
                po.HOST_LIBS.pop(po.MESH_NOP_LIB, None)
            md = cfg["pipeline_descriptors"]["mesh_render_pipeline_descriptors"][0]
            self.assertEqual(md["fragment_function_descriptor"], f"fnd:{po.MESH_NOP_LIB}.{po.MESH_NOP_ENTRY}")


@unittest.skipUnless(IS_DARWIN, "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW60Metal4TbdrPsoAndResidencyDarwin(unittest.TestCase):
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

        with tempfile.TemporaryDirectory(prefix="w60_metal4_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w60_harness.m"
            exe = td_path / "t_w60_harness"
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
