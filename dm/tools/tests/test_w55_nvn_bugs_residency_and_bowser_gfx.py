"""Wave 55 Track 3 (W55-3) verification suite:
  1. Production Bug #1: cbsize_table stale szgen after Ssave restore (args_dirty_w + t_replay_trim 23/23).
  2. Production Bug #2: vstream_inst_or_zero_now stream-bound hole (st >= S.nstream).
  3. Production Bug #3: const nvn_refl *rf pointer ABA in vs_c[4] & g_vb_fast (NvShader/NvProg dealloc/evict + t_vbuf 173/173).
  4. res_add_at_() 4096-entry direct-mapped epoch hit-memo + deferred allocatedSize + res_apply_ops stack batch[64].
  5. Bowser gpu_keep pre-cool stand-down (nvn_gpu_keep.inc) & nvn_queue footprint-slope shedding (nvn_queue.inc).
  6. 128 B batched NEON nvn_hm_eq() in dm/gfx/nvn/nvn_hmap.h.
  7. Zero-alloc rx_commit() & class-guarded storeAction IMP cache in dm/gfx/nvn/nvn_rec.h.

Cross-platform static & invariant verification runs on Windows, Linux, and macOS.
Darwin arm64 native tests compile & execute real C/ObjC harnesses on Apple Silicon.
"""

from pathlib import Path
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
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_GPU_KEEP_INC = NVN_DIR / "nvn_gpu_keep.inc"
NVN_QUEUE_INC = NVN_DIR / "nvn_queue.inc"
NVN_HMAP_H = NVN_DIR / "nvn_hmap.h"
NVN_REC_H = NVN_DIR / "nvn_rec.h"
T_REPLAY_TRIM_M = GFX_TESTS_DIR / "t_replay_trim.m"
T_VBUF_M = GFX_TESTS_DIR / "t_vbuf.m"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    NVN_MTL_M,
    NVN_GPU_KEEP_INC,
    NVN_QUEUE_INC,
    NVN_HMAP_H,
    NVN_REC_H,
    T_REPLAY_TRIM_M,
    T_VBUF_M,
    THIS_TEST,
)


HMAP_NEON_BENCH_C = r"""
#include <arm_neon.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_hmap.h"

static int hm_eq_16b_ref(const void *a, const void *b, uint32_t len) {
    const uint8_t *pa = (const uint8_t *)a, *pb = (const uint8_t *)b;
    for (; len >= 16; pa += 16, pb += 16, len -= 16) {
        uint8x16_t d = veorq_u8(vld1q_u8(pa), vld1q_u8(pb));
        if (vmaxvq_u8(d)) return 0;
    }
    while (len--) if (*pa++ != *pb++) return 0;
    return 1;
}

static double ticks_to_ns(uint64_t dt) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)dt * (double)tb.numer / (double)tb.denom;
}

int main(void) {
    uint8_t a[528], b[528];
    for (uint32_t i = 0; i < sizeof(a); i++) a[i] = (uint8_t)((i * 131u + 37u) & 0xffu);

    // Exhaustive parity vs memcmp for ALL sizes 0..512 and single-bit flips at EVERY offset
    for (uint32_t len = 0; len <= 512; len++) {
        memcpy(b, a, len);
        int want = (memcmp(a, b, len) == 0);
        int got = nvn_hm_eq(a, b, len);
        if (want != got) {
            fprintf(stderr, "FAIL equal len=%u want=%d got=%d\n", len, want, got);
            return 1;
        }
        for (uint32_t off = 0; off < len; off++) {
            for (unsigned bit = 0; bit < 8; bit++) {
                b[off] ^= (uint8_t)(1u << bit);
                int w = (memcmp(a, b, len) == 0);
                int g = nvn_hm_eq(a, b, len);
                if (w != g) {
                    fprintf(stderr, "FAIL flip len=%u off=%u bit=%u want=%d got=%d\n", len, off, bit, w, g);
                    return 1;
                }
                b[off] = a[off];
            }
        }
    }

    // Benchmark 204 B PSO key and 424 B PSO key vs 16 B loop
    const uint32_t sizes[2] = {204, 424};
    volatile int sink = 0;
    for (int s = 0; s < 2; s++) {
        uint32_t L = sizes[s];
        memcpy(b, a, L);
        const int iters = 2000000;
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += hm_eq_16b_ref(a, b, L);
        double ns_ref = ticks_to_ns(mach_absolute_time() - t0) / iters;

        t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += nvn_hm_eq(a, b, L);
        double ns_opt = ticks_to_ns(mach_absolute_time() - t0) / iters;

        printf("nvn_hm_eq(%u B): ref16=%.2f ns opt128=%.2f ns speedup=%.2fx\n",
               L, ns_ref, ns_opt, ns_ref / (ns_opt > 0.001 ? ns_opt : 0.001));
    }
    if (sink < 0) printf("sink=%d\n", sink);
    printf("W55_HMAP_NEON PASS\n");
    return 0;
}
"""


GOV_BOWSER_C = r"""
#define NX_DM_GOV_STRONG 1
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "dm_gov.h"
#include "nvn_gpu_keep.h"

static inline int test_gk_gov_allowed(void) {
    if (dm_gov_is_precooling()) return 0;
    if (dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) return 0;
    return 1;
}

static inline int test_nq_slope_shed_needed(void) {
    uint32_t avail_mb = dm_gov_avail_mb();
    int32_t fp_slope_mb = dm_gov_fp_slope_mb();
    return avail_mb > 0u && avail_mb < 2400u && fp_slope_mb >= 20;
}

int main(void) {
    memset(&dm_gov_ctrl_line_, 0, sizeof dm_gov_ctrl_line_);
    memset(&dm_gov_telem_line_, 0, sizeof dm_gov_telem_line_);

    // 1. Inactive governor -> passthrough
    assert(dm_gov_is_active() == 0);
    assert(dm_gov_is_precooling() == 0);
    assert(test_gk_gov_allowed() == 1);
    assert(test_nq_slope_shed_needed() == 0);

    // 2. Active governor with pre-cooling (drs_target_delta_pm <= -25) -> gk stands down -> GPU_KEEP_EV_STOPPED with 0 loss penalty
    nvn_gpu_keep k;
    memset(&k, 0, sizeof k);
    uint64_t t = 1000000000ull;
    for (int i = 0; i < GPU_KEEP_SETTLE + 2; i++) {
        t += 16666667ull;
        nvn_gpu_keep_period(&k, 1.0 / 60.0, t);
    }
    t += 33333333ull;
    nvn_gpu_keep_period(&k, 1.0 / 30.0, t);
    int ev_start = nvn_gpu_keep_step(&k, t, 14.0, test_gk_gov_allowed());
    assert(ev_start == GPU_KEEP_EV_START);
    assert(k.state == GPU_KEEP_PROBE);

    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, -30, memory_order_relaxed);
    assert(dm_gov_is_precooling() == 1);
    assert(test_gk_gov_allowed() == 0);
    t += 50000000ull;
    int ev_stop = nvn_gpu_keep_step(&k, t, 14.0, test_gk_gov_allowed());
    assert(ev_stop == GPU_KEEP_EV_STOPPED);
    assert(k.losses == 0);
    assert(k.state == GPU_KEEP_IDLE);

    // 3. SUPPRESS_GPU_ML flag also stands down keeper
    atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, 0, memory_order_relaxed);
    assert(dm_gov_is_precooling() == 0);
    assert(test_gk_gov_allowed() == 1);
    atomic_store_explicit(&dm_gov_ctrl_line_.rail_flags, NX_GOV_RAIL_SUPPRESS_GPU_ML, memory_order_relaxed);
    assert(test_gk_gov_allowed() == 0);

    // 4. nvn_queue footprint-slope shedding threshold checks
    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 50, memory_order_relaxed);
    assert(test_nq_slope_shed_needed() == 0);

    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 2400u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 20, memory_order_relaxed);
    assert(test_nq_slope_shed_needed() == 0);

    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 2399u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 19, memory_order_relaxed);
    assert(test_nq_slope_shed_needed() == 0);

    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 2399u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 20, memory_order_relaxed);
    assert(test_nq_slope_shed_needed() == 1);

    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 1200u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 64, memory_order_relaxed);
    assert(test_nq_slope_shed_needed() == 1);

    printf("W55_BOWSER_GOV PASS\n");
    return 0;
}
"""


RES_MEMO_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "../nvn/nvn_mtl.m"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

int main(void) { @autoreleasepool {
    mtl_init();
    id<MTLBuffer> b1 = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b2 = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    assert(b1 && b2);

    uintptr_t p1 = (uintptr_t)(__bridge void *)b1;
    uint32_t s1 = res_memo_slot(p1);
    uint32_t ep0 = g_res_memo_epoch;

    // First insert records entry in g_res_memo at current epoch
    res_add(b1);
    res_mu_lock();
    assert(g_res_memo[s1].ptr == p1 && g_res_memo[s1].epoch == ep0 && g_res_memo[s1].heap_done == 1);
    uint64_t qn_after_first = g_res_qn;
    res_mu_unlock();

    // Repeat res_add hits memo and queues zero residency ops
    for (int i = 0; i < 64; i++) res_add(b1);
    res_mu_lock();
    assert(g_res_qn == qn_after_first);
    res_mu_unlock();

    // Removal clears single-slot memo entry without global epoch flush
    res_remove(b1);
    res_mu_lock();
    assert(g_res_memo_epoch == ep0);
    assert(g_res_memo[s1].ptr == 0 && g_res_memo[s1].epoch != g_res_memo_epoch);
    res_mu_unlock();

    // Re-adding b1 re-inserts into residency set and updates memo epoch
    res_add(b1);
    res_mu_lock();
    assert(g_res_memo[s1].ptr == p1 && g_res_memo[s1].epoch == g_res_memo_epoch);
    // Test UINT32_MAX wraparound in res_memo_invalidate()
    g_res_memo_epoch = UINT32_MAX;
    res_memo_invalidate();
    assert(g_res_memo_epoch == 1);
    assert(g_res_memo[s1].ptr == 0 && g_res_memo[s1].epoch == 0);
    res_mu_unlock();

    // Production Bug #1: args_dirty_all_w(AW_RESTORE) bumps g_args_ub_szgen[0..5]
    uint64_t sg0 = g_args_ub_szgen[1];
    args_dirty_all_w(AW_RESTORE);
    assert(g_args_ub_szgen[1] == sg0 + 1);
    args_dirty_all_w(AW_QUEUE);
    assert(g_args_ub_szgen[1] == sg0 + 2);
    args_dirty_all_w(AW_OTHER);
    assert(g_args_ub_szgen[1] == sg0 + 3);

    // Production Bug #2: vstream_inst_or_zero_now catches stream >= S.nstream
    state_reset();
    assert(vstream_inst_or_zero_now() == 0);
    S.nstream = 1;
    S.stream[0].stride = 16; S.stream[0].divisor = 0;
    S.vbuf[0].address = 0x10000;
    assert(vstream_inst_or_zero_now() == 0);
    S.vbuf[5].address = 0x20000; S.stream[5].stride = 0; S.stream[5].divisor = 0;
    assert(vstream_inst_or_zero_now() != 0);

    // Production Bug #3: NvShader/NvProg dealloc bumps g_vlayout_gen & g_vbuf_state_gen
    uint64_t vl0 = g_vlayout_gen, vb0 = g_vbuf_state_gen;
    @autoreleasepool {
        NvShader *sh = [NvShader new];
        assert(sh != nil);
        assert(g_vlayout_gen > vl0 && g_vbuf_state_gen > vb0);
    }
    assert(g_vlayout_gen >= vl0 + 2 && g_vbuf_state_gen >= vb0 + 2);

    res_remove(b1);
    res_commit();
    mtl_drain();
    printf("W55_RES_MEMO_AND_BUGS PASS\n");
    return 0;
} }
"""


class TestW55NvnBugsResidencyAndBowserStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self) -> None:
        for p in OWNED_FILES:
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {p}")

    def test_no_new_env_switches(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO_ROOT / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_aa_mpp_on_and_native_scale_preserved(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertRegex(
            aa_mpp_body,
            r"(?:\breturn\s+(?:0|\(?TARGET_OS_IPHONE(?:\s*&&\s*!TARGET_OS_MACCATALYST)?\)?\s*\?\s*1\s*:\s*0);|#else\s+return\s+0;\s*#endif)\s*$",
            "DM_POST_AA_MPP default must stay preserved",
        )
        self.assertNotIn("dm_gov", aa_mpp_body)

    def test_bug1_cbsize_szgen_restore_and_t_replay_trim(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fn = mtl.split("static inline void args_dirty_w(int st, uint8_t w) {", 1)[1].split("}", 1)[0]
        self.assertIn("w == AW_RESTORE || w == AW_QUEUE || w == AW_OTHER", fn)
        self.assertIn("g_args_ub_szgen[st]++;", fn)

        trim = T_REPLAY_TRIM_M.read_text(encoding="utf-8")
        self.assertGreaterEqual(trim.count("g_args_ub_szgen[1]++;"), 4)

    def test_bug2_vstream_inst_or_zero_now_stream_bound_hole(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fn = mtl.split("static inline uint32_t vstream_inst_or_zero_now(void) {", 1)[1].split("}", 1)[0]
        self.assertIn("for (int s = 0; s < 16; s++)", fn)
        self.assertIn("S.vbuf[s].address", fn)
        self.assertIn("S.stream[s].divisor", fn)
        self.assertIn("S.stream[s].stride == 0", fn)

    def test_bug3_vlayout_aba_and_t_vbuf(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("static inline void vlayout_aba_bump(void)", mtl)
        self.assertIn("__atomic_fetch_add(&g_vlayout_gen, 1, __ATOMIC_RELAXED);", mtl)
        self.assertIn("__atomic_fetch_add(&g_vbuf_state_gen, 1, __ATOMIC_RELAXED);", mtl)
        sh_impl = mtl.split("@implementation NvShader", 1)[1].split("@end", 1)[0]
        self.assertIn("vlayout_aba_bump();", sh_impl)
        pr_impl = mtl.split("@implementation NvProg", 1)[1].split("@end", 1)[0]
        self.assertIn("vlayout_aba_bump();", pr_impl)
        stale_fn = mtl.split("static void shader_keep_stale(", 1)[1].split("\n", 1)[0]
        self.assertIn("vlayout_aba_bump();", stale_fn)
        forget_fn = mtl.split("void mtl_prog_forget(", 1)[1].split("\n\n", 1)[0]
        self.assertIn("vlayout_aba_bump();", forget_fn)

        vbuf = T_VBUF_M.read_text(encoding="utf-8")
        self.assertIn("S.vbuf[0].size = 32; g_vbuf_state_gen++;", vbuf)
        self.assertIn("rf.nv = 2; rf.v[1].nvn = 1; pso_vert_dirty(); g_vbuf_state_gen++;", vbuf)
        self.assertIn("S.attr[0].stream = 0; pso_vert_dirty();", vbuf)

    def test_res_add_epoch_hit_memo_and_batched_apply(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("enum { RES_MEMO_N = 4096, RES_MEMO_MASK = RES_MEMO_N - 1 };", mtl)
        self.assertIn("g_res_memo[RES_MEMO_N];", mtl)
        self.assertIn("static uint32_t g_res_memo_epoch = 1;", mtl)
        self.assertIn("((p >> 4) ^ (p >> 16)) & RES_MEMO_MASK", mtl)
        self.assertIn("if (++g_res_memo_epoch == 0)", mtl)
        self.assertIn("memset(g_res_memo, 0, sizeof g_res_memo);", mtl)
        # Invalidation on remove + OOM + drop_all (3 call sites + 1 definition)
        self.assertGreaterEqual(mtl.count("res_memo_invalidate("), 4)

        res_add_body = mtl.split("static void res_add_at_(id<MTLAllocation> allocation,", 1)[1].split("static void res_remove(", 1)[0]
        memo_idx = res_add_body.index("g_res_memo[slot].ptr == rptr")
        contains_idx = res_add_body.index("[g_res_objects containsObject:r]")
        alloc_sz_idx = res_add_body.index("uint64_t rsz = r.allocatedSize;")
        self.assertLess(memo_idx, contains_idx, "hit-memo must run before NSHashTable lookup")
        self.assertLess(contains_idx, alloc_sz_idx, "allocatedSize must be deferred past containsObject: check")

        # Stack-batched residency set apply
        self.assertIn("static void res_apply_ops(const res_op *q, size_t n)", mtl)
        self.assertIn("__unsafe_unretained id<MTLAllocation> batch[64];", mtl)
        self.assertIn("[g_res addAllocations:batch count:bn];", mtl)
        self.assertIn("[g_res removeAllocations:batch count:bn];", mtl)

    def test_bowser_gpu_keep_precool_and_queue_slope_shedding(self) -> None:
        gk = NVN_GPU_KEEP_INC.read_text(encoding="utf-8")
        allowed_fn = gk.split("static const char *gk_allowed(", 1)[1].split("static int gk_why_held(", 1)[0]
        self.assertIn("dm_gov_is_precooling()", allowed_fn)
        self.assertIn("dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML", allowed_fn)
        main_fn = gk.split("static void *gpu_keep_main(", 1)[1]
        self.assertIn("dm_gov_is_precooling()", main_fn)
        self.assertIn("NX_GOV_RAIL_SUPPRESS_GPU_ML", main_fn)

        q = NVN_QUEUE_INC.read_text(encoding="utf-8")
        self.assertIn('#include "../../host/dm_gov.h"', q)
        self.assertIn("dm_gov_avail_mb()", q)
        self.assertIn("dm_gov_fp_slope_mb()", q)
        self.assertIn("avail_mb > 0u && avail_mb < 2400u && fp_slope_mb >= 20", q)
        self.assertIn("nq_spare_shed_slack(", q)
        self.assertIn("nq_job_pool_shed_slack(", q)

    def test_nvn_hmap_128b_batched_neon(self) -> None:
        hm = NVN_HMAP_H.read_text(encoding="utf-8")
        eq_fn = hm.split("static inline int nvn_hm_eq(", 1)[1].split("static inline void nvn_hm_init(", 1)[0]
        self.assertIn("len >= 128", eq_fn)
        self.assertIn("pa + 112", eq_fn)
        self.assertIn("veorq_u8(", eq_fn)
        self.assertIn("vorrq_u8(", eq_fn)
        self.assertIn("vmaxvq_u8(", eq_fn)
        self.assertIn("vmaxvq_u32(", eq_fn)
        self.assertIn("len >= 64", eq_fn)
        self.assertIn("len >= 32", eq_fn)
        self.assertIn("len >= 16", eq_fn)

    def test_nvn_rec_zero_alloc_rx_commit_and_store_action_imps(self) -> None:
        rec = NVN_REC_H.read_text(encoding="utf-8")
        self.assertIn("DM_LINE(os_unfair_lock, g_rx_batch_lk, OS_UNFAIR_LOCK_INIT);", rec)
        self.assertIn("typedef struct rx_batch", rec)
        self.assertIn("rx_batch_take(", rec)
        self.assertIn("rx_batch_put(", rec)
        rx_commit_body = rec.split("static void rx_commit(", 1)[1].split("static void rx_flush(", 1)[0]
        self.assertNotIn("NSMutableArray", rx_commit_body)
        self.assertNotIn("NSMutableData", rx_commit_body)
        self.assertNotIn("addObject:", rx_commit_body)

        self.assertIn("@selector(setColorStoreAction:atIndex:)", rec)
        self.assertIn("@selector(setDepthStoreAction:)", rec)
        self.assertIn("@selector(setStencilStoreAction:)", rec)
        self.assertIn("g_rx_re_imp.storeC(e, g_rx_re_imp.s_storeC,", rec)
        self.assertIn("g_rx_re_imp.storeD(e, g_rx_re_imp.s_storeD,", rec)
        self.assertIn("g_rx_re_imp.storeS(e, g_rx_re_imp.s_storeS,", rec)
        self.assertIn("object_getClass(e) == g_rx_re_imp.cls", rec)


@unittest.skipUnless(sys.platform == "darwin", "Live ARM64 + Metal 4 tests run on Apple Silicon macOS")
class TestW55NvnBugsResidencyAndBowserDarwin(unittest.TestCase):
    def test_nvn_hmap_128b_neon_parity_and_speedup(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w55_hmap_") as td:
            tdir = Path(td)
            src = tdir / "t_w55_hmap.c"
            exe = tdir / "t_w55_hmap"
            src.write_text(HMAP_NEON_BENCH_C, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    f"-I{NVN_DIR}",
                    "-o", str(exe), str(src),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"run failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W55_HMAP_NEON PASS", run.stdout)

    def test_bowser_precool_and_queue_slope_shedding(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w55_bowser_") as td:
            tdir = Path(td)
            src = tdir / "t_w55_bowser.c"
            exe = tdir / "t_w55_bowser"
            src.write_text(GOV_BOWSER_C, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-O2", "-Wall", "-Wextra", "-Werror",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    f"-I{HOST_DIR}", f"-I{NVN_DIR}",
                    "-o", str(exe), str(src),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"run failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W55_BOWSER_GOV PASS", run.stdout)

    def test_res_memo_and_nvn_bug_suites(self) -> None:
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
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

        def build_and_run(td_path: Path, name: str, src_path: Path) -> str:
            exe = td_path / name
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function",
                "-Werror=implicit-function-declaration",
                "-Werror=int-conversion",
                "-Werror=incompatible-function-pointer-types",
                "-fobjc-arc", "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}", f"-I{ZSTD_DIR}", f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}", f"-I{msl_h_dir}",
                "-o", str(exe), str(src_path),
                str(NVN_DIR / "hle_nvn.c"),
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
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, f"{name} compile failed:\n{cc.stderr}")
            run_env = dict(os.environ)
            run_env.pop("MTL_DEBUG_LAYER", None)
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env)
            self.assertEqual(res.returncode, 0, f"{name} failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            return res.stdout

        with tempfile.TemporaryDirectory(prefix="w55_nvn_") as td:
            td_path = Path(td)
            out_trim = build_and_run(td_path, "t_replay_trim", T_REPLAY_TRIM_M)
            self.assertIn("23 checks, 0 failed", out_trim)

            out_vbuf = build_and_run(td_path, "t_vbuf", T_VBUF_M)
            self.assertIn(", 0 failed", out_vbuf)

            memo_src = td_path / "t_w55_res_memo.m"
            memo_src.write_text(RES_MEMO_HARNESS_M, encoding="utf-8", newline="\n")
            out_memo = build_and_run(td_path, "t_w55_res_memo", memo_src)
            self.assertIn("W55_RES_MEMO_AND_BUGS PASS", out_memo)


if __name__ == "__main__":
    unittest.main()
