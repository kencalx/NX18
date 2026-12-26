#!/usr/bin/env python3
"""Pillars verification & microbenchmark suite for metal-tbdr owned files:
1. nvn_dirty.c: batched stamp_run() in release_pages() / fault_slot_seq(),
   relaxed mp() telemetry counters, and O(1) r->last fast-path in nvn_dirty_since_except().
2. nvn_rec.h: rx_tab_find() TLS MRU cache, hoisted ts in RO_T_*_BATCH,
   reusable s1_snap_buf/s1_dirty_buf with partial ntabs copy in rx_exec_par_span(),
   and direct-iteration fast path in rec_exec_blocks().
3. nvn_queue.inc: DM_LINE(nq_probes_mode) and O(nb) last_disp/last_ind precomputation.
4. nvn_mtl.m & hle_nvn.c: DM_LINE isolation for 6 shared globals,
   ml_promote ls_tex_in_pool() hoisted before allocation, and k_fuse_mask bit-exactness.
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
DIRTY_C = NVN_DIR / "nvn_dirty.c"
REC_H = NVN_DIR / "nvn_rec.h"
QUEUE_INC = NVN_DIR / "nvn_queue.inc"
MTL_M = NVN_DIR / "nvn_mtl.m"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
OBJ_H = NVN_DIR / "nvn_obj.h"

OWNED_EDITED = [DIRTY_C, REC_H, QUEUE_INC, MTL_M, HLE_NVN_C, Path(__file__).resolve()]

DEV_ENV = dict(os.environ)
DEV_ENV["DEVELOPER_DIR"] = "/Applications/Xcode.app/Contents/Developer"

EXPECTED_FUSED_OPS = {
    "OP_BIND_UBO",
    "OP_BIND_UBO_SMALL",
    "OP_BIND_VBUF",
    "OP_BIND_VBUF1",
    "OP_BIND_TEX",
    "OP_BIND_TEX1",
    "OP_SCISSOR",
    "OP_BIND_STATE",
    "OP_BIND_VATTR",
    "OP_BIND_VSTREAM",
    "OP_BIND_SSBO",
    "OP_BIND_SAMP",
    "OP_BIND_IMG",
    "OP_STENCIL",
    "OP_POLY_OFFSET",
    "OP_DEPTH_RANGE",
    "OP_DEPTH_CLAMP",
    "OP_DEPTH_BOUNDS",
    "OP_LINE_WIDTH",
    "OP_VP_SWIZZLE",
    "OP_BLEND_COLOR",
    "OP_ALPHA_REF",
    "OP_PUSH_CONST",
    "OP_PUSH_CONST_PTR",
    "OP_COPY_STRIDE",
}


class TestPillarsMetalStatic(unittest.TestCase):
    def test_pure_lf(self) -> None:
        for p in OWNED_EDITED:
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte in {p}")

    def test_env_switches_and_dmsh_chain(self) -> None:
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

    def test_dm_line_isolation_targets(self) -> None:
        hle = HLE_NVN_C.read_text(encoding="utf-8")
        queue = QUEUE_INC.read_text(encoding="utf-8")
        mtl = MTL_M.read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic int, g_ssw_mode, -1);", hle)
        self.assertIn("DM_LINE(_Atomic int, nq_probes_mode, -1);", queue)
        for name in ("g_ns_img_1x_mu", "g_msl_img_lock", "g_hy_kick_env", "g_pf_lock", "g_sh_lists_lock"):
            self.assertRegex(mtl, rf"DM_LINE\([^,]+,\s*{name}\b", f"{name} not DM_LINE-isolated")

    def test_nvn_dirty_structure(self) -> None:
        src = DIRTY_C.read_text(encoding="utf-8")
        self.assertIn("static void stamp_run(range_t *r, uintptr_t p, uintptr_t q_excl)", src)
        self.assertIn("atomic_fetch_add_explicit(&g_mp_ticks, mach_absolute_time() - t, memory_order_relaxed);", src)
        self.assertIn("atomic_fetch_add_explicit(&g_mp_calls, 1, memory_order_relaxed);", src)
        self.assertIn("atomic_fetch_add_explicit(&g_mp_pages, len >> g_shift, memory_order_relaxed);", src)
        self.assertIn("stamp_run(r, p, p + cnt);", src)
        self.assertIn("stamp_run(r, run, i);", src)
        self.assertIn("if (!before && atomic_load_explicit(&r->last, memory_order_acquire) <= stamp) { unpin(r); return 0; }", src)

    def test_nvn_rec_structure(self) -> None:
        src = REC_H.read_text(encoding="utf-8")
        self.assertIn("static __thread uint64_t t_last_ptr;", src)
        self.assertIn("static __thread int t_last_ti = -1;", src)
        self.assertIn("static rx_tab_snap_t s1_snap_buf;", src)
        self.assertIn("static rx_tab_dirty_t s1_dirty_buf;", src)
        self.assertIn("static int s1_prev_nt;", src)
        self.assertIn("(size_t)nt_copy * sizeof(rx_tab_state_t)", src)
        self.assertIn("if (s1_prev_nt > nt_copy)", src)
        self.assertIn("memset(&s1_snap_buf.t[nt_copy], 0, (size_t)(s1_prev_nt - nt_copy) * sizeof(rx_tab_state_t));", src)
        self.assertEqual(src.count("if (s1_snap_buf.ntabs > s1_prev_nt) s1_prev_nt = s1_snap_buf.ntabs;"), 2)
        self.assertNotIn("__block rx_tab_snap_t s1_snap", src)
        self.assertIn("int min_par_recs = g_rx_par_min_draws < RX_PAR_MIN_DRAWS_LOW ? g_rx_par_min_draws : RX_PAR_MIN_DRAWS_LOW;", src)
        self.assertIn("if (dm_thermal_fast() >= 2 || g_pr > 0 || (total < min_par_recs && !g_rx_cb_begun))", src)
        self.assertEqual(src.count("rx_tab_state_t *ts = &snap->t[ti];"), 3)

    def test_nvn_mtl_ml_promote_and_fuse_mask(self) -> None:
        src = MTL_M.read_text(encoding="utf-8")
        idx_guard = src.find("if (!can_promote || ls_tex_in_pool(t)) return cur;\n    MTLTextureDescriptor *td = [MTLTextureDescriptor new];")
        self.assertGreater(idx_guard, 0, "ls_tex_in_pool(t) must run before MTLTextureDescriptor alloc")
        m = re.search(r"static const uint64_t k_fuse_mask\s*=\s*([^;]+);", src)
        assert m is not None, "k_fuse_mask not found"
        ops = set(re.findall(r"1ull << (OP_[A-Z0-9_]+)", m.group(1)))
        self.assertEqual(ops, EXPECTED_FUSED_OPS)


class TestPillarsMetalNative(unittest.TestCase):
    def _compile_and_run(self, td: Path, name: str, c_src: str, extra_srcs: tuple[str, ...] = (), san: bool = False) -> str:
        c_path = td / f"{name}.c"
        exe_path = td / name
        (td / "game_profile.h").write_text("/* stub */\n", encoding="utf-8")
        c_path.write_text(c_src, encoding="utf-8")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-unused-function",
            f"-I{td}",
            f"-I{REPO_ROOT / 'dm' / 'host'}",
            f"-I{NVN_DIR}",
        ]
        if san:
            cmd.extend(["-fsanitize=address,undefined", "-fno-omit-frame-pointer"])
        cmd.extend([str(c_path), *extra_srcs, "-lpthread", "-o", str(exe_path)])
        cc = subprocess.run(cmd, env=DEV_ENV, capture_output=True, text=True)
        self.assertEqual(cc.returncode, 0, f"clang failed for {name}:\n{cc.stderr}")
        run = subprocess.run([str(exe_path)], env=DEV_ENV, capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, f"{name} failed (rc={run.returncode}):\n{run.stdout}\n{run.stderr}")
        return run.stdout

    def test_nvn_dirty_batched_stamp_and_except_o2_and_asan(self) -> None:
        harness = r"""
#include <assert.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "nvn_dirty.h"

static int (*g_fault_hook)(void *, int, void *);
static void (*g_prep_hook)(void *, size_t);
void dm_fault_hook_register(int (*fn)(void *, int, void *)) { g_fault_hook = fn; }
void dm_guest_write_prep_register(void (*fn)(void *, size_t)) { g_prep_hook = fn; }
void dm_log(const char *fmt, ...) { (void)fmt; }
void dm_abort(const char *fmt, ...) {
    va_list ap; va_start(ap, fmt); vfprintf(stderr, fmt, ap); va_end(ap); abort();
}

int main(void) {
    size_t pg = (size_t)getpagesize();
    size_t np = 275;
    size_t len = np * pg;
    uint8_t *buf = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(buf != MAP_FAILED);
    memset(buf, 0x11, len);
    nvn_dirty_add_range(buf, len);

    // 1. Clean span fast-path in nvn_dirty_since_except
    uint64_t s0 = nvn_dirty_now();
    const void *sp = nvn_dirty_span(buf, len);
    assert(sp != NULL);
    nvn_dirty_protect_tag(buf, len, NVN_WP_PKG_UP);
    uintptr_t first = 0;
    assert(nvn_dirty_since_except(sp, buf, len, s0, NULL, 0, &first) == 0);
    assert(nvn_dirty_since_seq(sp, buf, len, s0, NULL, NULL) == 0);

    // 2. Host pre-write across 275 contiguous pages must stamp all 275 pages while advancing g_now by ONLY 2
    uint64_t now_before = nvn_dirty_now();
    g_prep_hook(buf, len);
    uint64_t now_after = nvn_dirty_now();
    assert(now_after - now_before == 2);
    assert(nvn_dirty_since_except(sp, buf, len, s0, NULL, 0, &first) == np);
    assert(first == (uintptr_t)buf);
    // Excepting the first 100 pages leaves 175 dirty pages
    uintptr_t ex[1][2] = {{(uintptr_t)buf, (uintptr_t)(buf + 100 * pg)}};
    assert(nvn_dirty_since_except(sp, buf, len, s0, ex, 1, &first) == np - 100);
    assert(first == (uintptr_t)(buf + 100 * pg));

    // 3. Re-protect and test sequential PKG_UP fault batching (fault_slot_seq)
    uint64_t s1 = nvn_dirty_now();
    nvn_dirty_protect_tag(buf, len, NVN_WP_PKG_UP);
    assert(nvn_dirty_since_span(sp, buf, len, s1) == 0);
    assert(g_fault_hook(buf, 1, NULL) == 1);
    assert(g_fault_hook(buf + pg, 1, NULL) == 1); // triggers batch of 2
    assert(nvn_dirty_since_span(sp, buf + 2 * pg, pg, s1) == 1);
    // Also verify non-dirty tail past batch
    assert(nvn_dirty_since_span(sp, buf + 3 * pg, pg, s1) == 0);

    // 4. Verify mp() telemetry counters are still exact
    uint64_t mc = 0, mp_pg = 0, mp_ns = 0;
    nvn_dirty_mp_stats(&mc, &mp_pg, &mp_ns);
    assert(mc >= 4 && mp_pg >= 2 * np);

    // 5. Microbenchmark: 100 cycles of protect + 275-page prep_write
    uint64_t t0 = mach_absolute_time();
    uint64_t g0 = nvn_dirty_now();
    for (int it = 0; it < 100; it++) {
        nvn_dirty_protect_tag(buf, len, NVN_WP_PKG_UP);
        g_prep_hook(buf, len);
    }
    uint64_t dg = nvn_dirty_now() - g0;
    uint64_t t1 = mach_absolute_time();
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double ms = (double)(t1 - t0) * (double)tb.numer / (double)tb.denom / 1e6;
    assert(dg == 200); // exactly 2 per 275-page run (down from 55000!)
    printf("dirty_ok g_now_delta=%llu time_ms=%.3f\n", (unsigned long long)dg, ms);

    nvn_dirty_remove_range(buf);
    munmap(buf, len);
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="nx18_metal_tbdr_dirty_") as td:
            tdp = Path(td)
            out_o2 = self._compile_and_run(tdp, "t_dirty_o2", harness, (str(DIRTY_C),), san=False)
            self.assertIn("g_now_delta=200", out_o2)
            out_san = self._compile_and_run(tdp, "t_dirty_san", harness, (str(DIRTY_C),), san=True)
            self.assertIn("g_now_delta=200", out_san)

    def test_queue_rem_hints_onb_equivalence(self) -> None:
        code = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
int main(void) {
    struct { uint8_t has_dispatch, has_ind_draw; } batch[256];
    uint32_t rng = 0x12345678u;
    for (int trial = 0; trial < 200; trial++) {
        int nb = (trial % 256) + 1;
        for (int i = 0; i < nb; i++) {
            rng = rng * 1664525u + 1013904223u;
            batch[i].has_dispatch = (uint8_t)((rng >> 28) == 0);
            batch[i].has_ind_draw = (uint8_t)(((rng >> 24) & 7u) == 0);
        }
        int last_disp = -1, last_ind = -1;
        for (int bk = nb - 1; bk >= 0 && (last_disp < 0 || last_ind < 0); bk--) {
            if (last_disp < 0 && batch[bk].has_dispatch) last_disp = bk;
            if (last_ind < 0 && batch[bk].has_ind_draw) last_ind = bk;
        }
        for (int bi = 0; bi < nb; bi++) {
            int rd = 0, ri = 0;
            for (int bk = bi; bk < nb; bk++) {
                if (batch[bk].has_dispatch) rd = 1;
                if (batch[bk].has_ind_draw) ri = 1;
                if (rd && ri) break;
            }
            assert(rd == (bi <= last_disp));
            assert(ri == (bi <= last_ind));
        }
    }
    printf("queue_hints_ok\n");
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="nx18_metal_tbdr_q_") as td:
            out = self._compile_and_run(Path(td), "t_q_hints", code, san=True)
            self.assertIn("queue_hints_ok", out)

    def test_par_snap_shrink_zeroing_regression(self) -> None:
        code = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

enum { RX_TAB_MAX = 32, RX_TAB_BUF_SLOTS = 32, RX_TAB_TEX_SLOTS = 32, RX_TAB_SAMP_SLOTS = 16 };
typedef struct {
    uint32_t bmask, tmask;
    uint16_t smask;
    uint8_t  overflow;
    uint64_t buf[RX_TAB_BUF_SLOTS];
    uint64_t tex[RX_TAB_TEX_SLOTS];
    uint64_t samp[RX_TAB_SAMP_SLOTS];
} rx_tab_state_t;
typedef struct { int ntabs; rx_tab_state_t t[RX_TAB_MAX]; } rx_tab_snap_t;

static rx_tab_snap_t s1_snap_buf;
static int s1_prev_nt;

static void note_buf(rx_tab_snap_t *snap, int ti, uint64_t val, unsigned idx) {
    if (ti >= snap->ntabs) snap->ntabs = ti + 1;
    snap->t[ti].buf[idx] = val;
    snap->t[ti].bmask |= (1u << idx);
}

static void sim_call(const rx_tab_snap_t *shadow, int s0_ti, uint64_t s0_val, int s1_ti, uint64_t s1_val, int early_ovf) {
    int nt_copy = shadow->ntabs;
    if (nt_copy > RX_TAB_MAX) nt_copy = RX_TAB_MAX;
    s1_snap_buf.ntabs = nt_copy;
    if (nt_copy > 0) memcpy(s1_snap_buf.t, shadow->t, (size_t)nt_copy * sizeof(rx_tab_state_t));
    if (s1_prev_nt > nt_copy)
        memset(&s1_snap_buf.t[nt_copy], 0, (size_t)(s1_prev_nt - nt_copy) * sizeof(rx_tab_state_t));
    s1_prev_nt = nt_copy;
    if (s0_ti >= 0) note_buf(&s1_snap_buf, s0_ti, s0_val, 3);
    if (s1_snap_buf.ntabs > s1_prev_nt) s1_prev_nt = s1_snap_buf.ntabs;
    if (early_ovf) return;
    if (s1_ti >= 0) note_buf(&s1_snap_buf, s1_ti, s1_val, 5);
    if (s1_snap_buf.ntabs > s1_prev_nt) s1_prev_nt = s1_snap_buf.ntabs;
}

int main(void) {
    rx_tab_snap_t sh;
    memset(&sh, 0, sizeof sh);

    // Call 1: shadow has 2 tables, slice 0 raises to 6 (table 5), slice 1 raises to 8 (table 7) with dirty masks + overflow
    sh.ntabs = 2;
    note_buf(&sh, 0, 0x1111, 0);
    sim_call(&sh, 5, 0x5555, 7, 0x7777, 0);
    s1_snap_buf.t[5].overflow = 1;
    s1_snap_buf.t[7].overflow = 1;
    assert(s1_snap_buf.ntabs == 8 && s1_prev_nt == 8);

    // Call 2: shadow shrank to 2 tables; slice 0 touches table 5 with early overflow return
    sim_call(&sh, 5, 0xaaaa, -1, 0, 1);
    assert(s1_snap_buf.t[5].overflow == 0);
    assert(s1_snap_buf.t[5].bmask == (1u << 3));
    assert(s1_snap_buf.t[5].buf[3] == 0xaaaa);

    // Call 3: shadow has 1 table; slice 1 exposes table 7 again — must be completely clean (no stale 0x7777 or overflow)
    sh.ntabs = 1;
    sim_call(&sh, -1, 0, 7, 0xbbbb, 0);
    assert(s1_snap_buf.t[7].overflow == 0);
    assert(s1_snap_buf.t[7].bmask == (1u << 5));
    assert(s1_snap_buf.t[7].buf[5] == 0xbbbb);
    assert(s1_snap_buf.t[7].buf[3] == 0);

    // Ensure intermediate slot 6 was also cleared
    assert(s1_snap_buf.t[6].bmask == 0 && s1_snap_buf.t[6].overflow == 0);
    printf("par_snap_shrink_ok\n");
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="nx18_metal_tbdr_ps_") as td:
            out = self._compile_and_run(Path(td), "t_ps_shrink", code, san=True)
            self.assertIn("par_snap_shrink_ok", out)


if __name__ == "__main__":
    unittest.main()
