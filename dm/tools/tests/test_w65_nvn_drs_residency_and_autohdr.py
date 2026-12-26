#!/usr/bin/env python3
"""Wave 65-2 verification suite:
1. OOT cool-device voluntary CLPC parking DRS guard (nvn_drs_cool_pclk_guard).
2. Fast-patch shared_idle_locked_ex + treg_held_set r->stand protection (zero EPR_SHARED full rebuilds).
3. Urgent foreground res_commit_to cooperative tail-split preemption of background res_prewire.
4. Single-region mapped-RW fast vm_remap path in pool_buf_made_ (pool_vm_is_mapped_rw).
5. Native HDR10 PQ swapchain ANE diet in nvn_autohdr.inc & nvn_mtl.m.
6. AGX compiled-variants prewarm hygiene (per-row @autoreleasepool, periodic pbase_drain_all, PBASE_CAP=32768).
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_DRS_GPU_H = NVN_DIR / "nvn_drs_gpu.h"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
T_SHARED_IDLE_M = GFX_TESTS_DIR / "t_shared_idle.m"
GFX_MAKEFILE = GFX_TESTS_DIR / "Makefile"
T_W65_M = GFX_TESTS_DIR / "t_w65_drs_residency_poolwalk_autohdr.m"
THIS_FILE = Path(__file__).resolve()

OWNED_FILES = [
    HLE_NVN_C,
    NVN_DRS_GPU_H,
    NVN_MTL_M,
    NVN_AUTOHDR_INC,
    T_SHARED_IDLE_M,
    GFX_MAKEFILE,
    T_W65_M,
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


class TestW65NvnDrsResidencyAndAutoHdrStatic(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for path in OWNED_FILES:
            self.assertTrue(path.exists(), f"missing owned file: {path}")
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

    def test_1_cool_pclk_guard_wiring(self) -> None:
        drs_h = NVN_DRS_GPU_H.read_text(encoding="utf-8")
        hle = HLE_NVN_C.read_text(encoding="utf-8")
        guard = _extract_fn(drs_h, "static inline double nvn_drs_cool_pclk_guard(")
        self.assertIn("thermal == 0 && !low_power && !precooling && !fps_late && raw_busy < NVN_DRS_COOL_PCLK_BUSY", guard)
        self.assertIn("#define NVN_DRS_COOL_PCLK_BUSY 0.68", drs_h)
        tick = _extract_fn(hle, "static void drs_gpu_tick(uint64_t frame)")
        self.assertIn(
            "nvn_drs_cool_pclk_guard(dm_thermal_fast(), dm_low_power_now(), !g_drs_target_pinned && dm_gov_is_precooling(), raw_busy, g_drs.gpu_room, g_drs.fps_late, pclk)",
            tick,
        )
        self.assertNotIn("raw_busy < 0.55", tick)

    def test_2_shared_idle_fast_patch_and_stand_protection(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        held = _extract_fn(mtl, "static CFMutableSetRef treg_held_set(void)")
        self.assertIn("if (r->stand) treg_held_add(s, r->stand);", held)
        si = _extract_fn(mtl, "static uint32_t shared_idle_locked_ex(")
        self.assertIn("if (!treg_held) ser_note_all();", si)
        self.assertIn("else if (nsers) ser_note_many(sers, nsers);", si)
        self.assertIn("else ser_note(0);", si)
        tsi = T_SHARED_IDLE_M.read_text(encoding="utf-8")
        self.assertIn("g_ser_log[g_ser_gen % SER_LOG].serial == 0", tsi)
        self.assertIn("treg_ep() == ep0", tsi)
        self.assertIn("treg_ep() == ep_null0 + 1", tsi)

    def test_3_urgent_prewire_tail_split_and_chunk_preservation(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("static size_t g_pw_chunk = 16u << 20;", mtl)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_pw_urgent_want);", mtl)
        self.assertIn("static uint32_t g_pw_urgent_waiters;", mtl)
        fw_ex = _extract_fn(mtl, "static size_t fwire_all_ex(")
        self.assertIn("g_pw_urgent_want", fw_ex)
        self.assertIn("hows[i] = -2;", fw_ex)
        pw = _extract_fn(mtl, "static uint64_t res_prewire(uint64_t want)")
        self.assertIn("size_t slice_cap = t_rca_role != 0 ? MIN(g_pw_chunk, (size_t)(8u << 20)) : g_pw_chunk;", pw)
        self.assertIn("fwire_all_ex(&pw, k, t_rca_role != 0, &defer, &ndefer)", pw)
        self.assertIn("fw_prepend(&g_fwire, &g_nfwire, &g_cfwire, defer, ndefer);", pw)
        rc = _extract_fn(mtl, "static void res_commit_to_(uint64_t want, const char *site)")
        self.assertIn("g_pw_urgent_waiters++", rc)
        self.assertIn("!--g_pw_urgent_waiters", rc)

    def test_4_pool_vm_mapped_rw_fast_remap(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        rw_fn = _extract_fn(mtl, "static int pool_vm_is_mapped_rw(uintptr_t a, uintptr_t b)")
        self.assertIn("vm_region_64(", rw_fn)
        self.assertIn("(vi.protection & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE)", rw_fn)
        pm = _extract_fn(mtl, "static id<MTLBuffer> pool_buf_made_(")
        self.assertIn("pool_vm_is_mapped_rw(a, b)", pm)
        self.assertIn("usleep(2000);", pm)
        self.assertIn("zero-copy over mapped RW range", pm)

    def test_5_native_hdr_ane_diet(self) -> None:
        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("g_ah_native_hdr_active", ah)
        self.assertIn("g_ah_native_hdr_streak", ah)
        self.assertIn("g_ah_trim_drop_ane", ah)
        init_fn = _extract_fn(ah, "static void autohdr_ane_init_locked(void)")
        self.assertIn("g_ah_native_hdr_active", init_fn)
        enc_fn = _extract_fn(ah, "static id<MTLTexture> autohdr_neural_encode_tex(")
        self.assertIn("g_ah_native_hdr_active", enc_fn)
        idle_fn = _extract_fn(ah, "static void autohdr_neural_release_idle(void)")
        self.assertIn("int drop_ane = atomic_exchange_explicit(&g_ah_trim_drop_ane, 0, memory_order_acq_rel);", idle_fn)
        self.assertIn("autohdr_neural_release_now(1);", idle_fn)
        self.assertIn("autohdr_neural_release_now(0);", idle_fn)
        rel_fn = _extract_fn(ah, "static void autohdr_neural_release_now(int drop_ml_pso)")
        self.assertIn("if (m_drop) dm_gov_note_ah_ane(0u);", rel_fn)
        note_fn = _extract_fn(ah, "static void autohdr_neural_note_native_hdr(int native_hdr)")
        self.assertIn("autohdr_neural_release_idle();", note_fn)

        self.assertIn("static inline void autohdr_neural_note_native_hdr(int native_hdr)", mtl)
        pres = _extract_fn(mtl, "static int present_encode_m4_ex(")
        self.assertIn("if (live) autohdr_neural_note_native_hdr(native_hdr);", pres)
        enq = _extract_fn(mtl, "static uint64_t present_enqueue(")
        self.assertIn("if (present_src_hdr_kind(src.pixelFormat) > 0) autohdr_neural_note_native_hdr(2);", enq)

    def test_6_prewarm_hygiene_and_phase1_preserved(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("enum { PBASE_CAP = 32768 };", mtl)
        wt = _extract_fn(mtl, "static void warm_task_(WarmTask *t)")
        self.assertGreaterEqual(wt.count("@autoreleasepool"), 2)
        wp = _extract_fn(mtl, "static void warm_prepare(")
        self.assertIn("if (lines >= 8192 && ((i & 2047) == 2047)) pbase_drain_all();", wp)
        wf = _extract_fn(mtl, "static void warm_finish(void)")
        self.assertIn("if (atomic_load_explicit(&g_tu_low_flag, memory_order_relaxed)) pbase_drain_all();", wf)
        # Preserve w65_phase1 changes
        self.assertIn('#include "nvn_io.inc"', mtl)
        self.assertIn("dm_gpu_owner_ledger", mtl)
        self.assertIn("g_trt_heap_n", mtl)
        # Makefile target wired
        mk = GFX_MAKEFILE.read_text(encoding="utf-8")
        self.assertIn("t_w65_drs_residency_poolwalk_autohdr:", mk)
        self.assertIn("check_t_w65_drs_residency_poolwalk_autohdr: RUN_ENV = DM_NVN_BARRIER=game MTL_DEBUG_LAYER=1", mk)


DRS_EDGE_HARNESS_C = r"""
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include "nvn_drs_gpu.h"

int main(void) {
    // Boundary checks around 0.68
    assert(nvn_drs_cool_pclk_guard(0, 0, 0, 0.00, 0, 0, 1.44) == 0.0);
    assert(nvn_drs_cool_pclk_guard(0, 0, 0, 0.47, 0, 0, 1.44) == 0.0);
    assert(nvn_drs_cool_pclk_guard(0, 0, 0, 0.55, 0, 0, 1.89) == 0.0);
    assert(nvn_drs_cool_pclk_guard(0, 0, 0, 0.6799, 0, 0, 1.44) == 0.0);
    assert(nvn_drs_cool_pclk_guard(0, 0, 0, 0.6799, 1, 0, 1.44) == 0.0);
    assert(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.68, 0, 0, 1.44) - 1.44) < 1e-9);
    assert(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.72, 1, 0, 1.44) - 1.44) < 1e-9);

    // Non-cool / power / precooling / fps_late pass pclk through regardless of raw_busy or gpu_room
    assert(fabs(nvn_drs_cool_pclk_guard(1, 0, 0, 0.40, 1, 0, 1.44) - 1.44) < 1e-9);
    assert(fabs(nvn_drs_cool_pclk_guard(2, 0, 0, 0.40, 0, 0, 1.44) - 1.44) < 1e-9);
    assert(fabs(nvn_drs_cool_pclk_guard(0, 1, 0, 0.40, 1, 0, 1.44) - 1.44) < 1e-9);
    assert(fabs(nvn_drs_cool_pclk_guard(0, 0, 1, 0.40, 1, 0, 1.44) - 1.44) < 1e-9);
    assert(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.40, 1, 1, 1.44) - 1.44) < 1e-9);

    // Multi-window simulation: cool parking vs real power-cap throttling
    nvn_drs_gpu c;
    nvn_drs_gpu_init(&c, 75);
    uint64_t t = 1000000000ull;
    char why[192];
    nvn_drs_gpu_window(&c, t, 0.50, 4.40, 0, 10, why, sizeof why);

    // 16 windows of voluntary CLPC parking (1.44 GHz, raw_busy 0.50..0.64, CPU-late 52 fps, gpu_room=0)
    for (int i = 0; i < 16; i++) {
        t += NVN_DRS_WIN_NS;
        double rb = 0.50 + 0.008 * i;
        double load = nvn_drs_gpu_load(&c, rb, 52.0, 60.0, 1.1);
        double dp = nvn_drs_cool_pclk_guard(0, 0, 0, rb, c.gpu_room, c.fps_late, 1.44);
        assert(dp == 0.0);
        int k = nvn_drs_gpu_window(&c, t, load, dp, c.floor, 10, why, sizeof why);
        assert(k == NVN_DRS_NONE && c.floor == 0);
    }

    // Genuine throttling at 72% raw_busy & 1.44 GHz steps down within 4-5 windows
    int stepped = 0;
    for (int i = 0; i < 8; i++) {
        t += NVN_DRS_WIN_NS;
        double load = nvn_drs_gpu_load(&c, 0.72, 48.0, 60.0, 1.0);
        double dp = nvn_drs_cool_pclk_guard(0, 0, 0, 0.72, c.gpu_room, c.fps_late, 1.44);
        assert(fabs(dp - 1.44) < 1e-9);
        int k = nvn_drs_gpu_window(&c, t, load, dp, c.floor, 10, why, sizeof why);
        if (k == NVN_DRS_DOWN_CLOCK) { stepped = 1; break; }
    }
    assert(stepped == 1 && c.floor == 1);
    printf("W65_DRS_GUARD_EDGE_OK\n");
    return 0;
}
"""


class TestW65DrsCoolPclkGuardNative(unittest.TestCase):
    def test_compile_and_run_drs_cool_pclk_guard(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w65_drs_") as td:
            src = Path(td) / "t_drs_guard.c"
            exe = Path(td) / "t_drs_guard"
            src.write_text(DRS_EDGE_HARNESS_C, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{NVN_DIR}",
                    str(src),
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"clang failed:\n{cc.stdout}\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"harness failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W65_DRS_GUARD_EDGE_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
