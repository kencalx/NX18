"""Wave 57 Track 3 (W57-3) verification suite:
NVN Present Margin Telemetry, SDR-Only Auto-HDR EDR Taper, Hitch-Shield Sweep
Deferral & Predictive Slope Unwire/Pool Acceleration, MetalFX Spatial Scaler
Keep-MRU-1 LRU Trim, PSO/Archive Compiler Arbitration & Mesh PSO Telemetry.

Cross-platform static checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 3 owned files.
  2. Zero new/removed DM_* environment switches (`env_switches.py --check` + git diff).
  3. `aa_mpp_on()` body still contains zero `dm_gov` references (W51/W54/W55 guardrail).
  4. Non-FrameGen `present_margin_us` wiring in `present_now()` feedback handler.
  5. `present_edr_param()` SDR-only `dm_gov_edr_headroom_cap(hr, 0)` vs untouched HDR10/scRGB.
  6. Hitch-Shield sweep deferral (`mtl_sub_begin`, `up_unwire_sweep`, `tex_idle_commit`) +
     Wave 56 `mtl_sub_commit` layout preservation + predictive slope unwire/spare acceleration.
  7. `up_mfx_trim_lru(uint64_t fence)` keep-MRU-1 LRU trim on `TRIM_FOOT` (`foot`), keeping
     full `up_mfx_trim(level, fence)` on `TRIM_LOW` / warning / critical / bg.
  8. `compact_hold()` (`g_cpass_hold_test >= 0` fixture guard) & `pm_kick_ok()` compile-storm
     / precooling dynamic cap (8 -> 2).
  9. `nvn_geometry.inc` `mtk_pso` (`dm_gov_note_pso_compile`) and `mtk_pm_pso`
     (`dm_gov_note_pso_inflight`) telemetry.

Darwin arm64 native C11 behavioral harness (skipped cleanly on non-Darwin):
  Exercises the exact Wave 57 `dm_gov.h` inline helpers and W57-3 algorithms under
  strict `-std=gnu11 -O2 -Wall -Wextra -Werror`.
"""

from __future__ import annotations

import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
ENV_SWITCHES_PY = REPO_ROOT / "dm" / "tools" / "env_switches.py"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_GEOMETRY_INC = NVN_DIR / "nvn_geometry.inc"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES: tuple[Path, ...] = (
    NVN_MTL_M,
    NVN_GEOMETRY_INC,
    THIS_TEST,
)

IS_DARWIN = platform.system() == "Darwin"
STRICT_C11_FLAGS: tuple[str, ...] = (
    "-std=gnu11",
    "-O2",
    "-g",
    "-Wall",
    "-Wextra",
    "-Werror",
    "-Werror=implicit-function-declaration",
    "-Werror=int-conversion",
    "-Werror=incompatible-function-pointer-types",
)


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
            c = src[i]
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    return src[idx : i + 1]
        raise AssertionError(f"Unclosed braces in {sig_prefix}")


class TestW57NvnPresentSweepsAndPsoArbStatic(unittest.TestCase):
    def test_pure_lf_across_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        r = subprocess.run(
            [sys.executable, str(ENV_SWITCHES_PY), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

        pat = re.compile(r'"(DM_[A-Z0-9_]+)"')
        diff = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "diff", "HEAD", "--", str(NVN_MTL_M), str(NVN_GEOMETRY_INC)],
            capture_output=True,
            text=True,
        )
        if diff.returncode == 0:
            added = "\n".join(
                ln[1:] for ln in diff.stdout.splitlines() if ln.startswith("+") and not ln.startswith("+++")
            )
            removed = "\n".join(
                ln[1:] for ln in diff.stdout.splitlines() if ln.startswith("-") and not ln.startswith("---")
            )
            self.assertEqual(set(pat.findall(added)) - set(pat.findall(removed)), set())
            self.assertEqual(set(pat.findall(removed)) - set(pat.findall(added)), set())

    def test_aa_mpp_on_untouched_no_dm_gov(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertNotIn("dm_gov", aa_mpp_body)

    def test_non_framegen_present_margin_us_wiring(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fn = _extract_fn(mtl, "static int present_now(")
        self.assertIn("if (fg_on()) fg_paced(target_ts, f.GPUEndTime, 0);", fn)
        self.assertIn("else if (target_ts > 0 && f.GPUEndTime > 0)", fn)
        self.assertIn("double margin_us_d = (target_ts - f.GPUEndTime) * 1e6;", fn)
        self.assertIn("if (margin_us_d > 64000.0) margin_us_d = 64000.0;", fn)
        self.assertIn("else if (margin_us_d < -64000.0) margin_us_d = -64000.0;", fn)
        self.assertIn("dm_gov_note_present_margin_us((int32_t)llround(margin_us_d), 0u);", fn)

    def test_present_edr_param_sdr_only_cap_and_hdr10_passthrough(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        fn = _extract_fn(mtl, "static float present_edr_param(")
        idx_hdr_ret = fn.index("return kind == 2 ? -(100.0f + hr) : -hr;")
        idx_cap = fn.index("hr = dm_gov_edr_headroom_cap(hr, 0);")
        idx_sdr_ret = fn.index("return hr;")
        self.assertLess(idx_hdr_ret, idx_cap, "native HDR10/scRGB must return before SDR headroom cap")
        self.assertLess(idx_cap, idx_sdr_ret, "SDR headroom must be capped before returning")

    def test_hitch_shield_sweep_deferral_and_predictive_slope_accel(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        # Predictive RAM tightness helper
        tight_fn = _extract_fn(mtl, "static inline int gov_mem_tight_now(void)")
        self.assertIn("if (!dm_gov_is_active()) return 0;", tight_fn)
        self.assertIn("av > 0u && av < 2200u && dm_gov_fp_slope_mb() >= 20", tight_fn)
        self.assertIn("dm_gov_rec_free_cap(64) <= 32", tight_fn)

        # mtl_sub_begin gates periodic up_unwire_sweep(1) on !dm_gov_shield_defer_sweeps()
        sub_begin = _extract_fn(mtl, "void mtl_sub_begin(void)")
        self.assertIn(
            "if (atomic_load_explicit(&g_mp_cur, memory_order_relaxed) || tu_low_or_burst() || gov_mem_tight_now() || !dm_gov_shield_defer_sweeps())",
            sub_begin,
        )
        self.assertIn("up_unwire_sweep(1);", sub_begin)

        # mtl_sub_commit keeps Wave 56 layout (tex_idle_commit outside defer_idle block)
        sub_commit = mtl.split("uint64_t mtl_sub_commit(void) {", 1)[1].split("treg_res_check();", 1)[0]
        after_if = sub_commit.split("shared_idle_commit();", 1)[1]
        self.assertIn("}\n    tex_idle_commit();", after_if)

        # tex_idle_commit defers ONLY non-pressure sweeps on dm_gov_shield_defer_sweeps()
        tidle_fn = _extract_fn(mtl, "static void tex_idle_commit(void)")
        self.assertIn(
            "if (!want && !for_press && !atomic_load_explicit(&g_mp_cur, memory_order_relaxed) && !tu_low_or_burst() && dm_gov_shield_defer_sweeps()) return;",
            tidle_fn,
        )

        # up_unwire_sweep defers idle_rule during burst and accelerates UNW_IDLE_NS 3.0s -> 1.0s when tight
        unw_fn = _extract_fn(mtl, "static void up_unwire_sweep(int idle_rule)")
        self.assertIn(
            "if (!atomic_load_explicit(&g_mp_cur, memory_order_relaxed) && !tu_low_or_burst() && !gov_mem_tight_now() && dm_gov_shield_defer_sweeps()) return;",
            unw_fn,
        )
        self.assertIn("uint64_t unw_idle_ns = gov_mem_tight_now() ? 1000000000ull : (uint64_t)UNW_IDLE_NS;", unw_fn)
        self.assertIn("now - p->up_ns < unw_idle_ns", unw_fn)

        # Spare pool retention halved when tight (preserving >= 1 spare / 1 block if nominal > 1)
        spares_fn = _extract_fn(mtl, "static int pool_spares(void)")
        self.assertIn("if (cap > 1 && gov_mem_tight_now())", spares_fn)
        self.assertIn("cap >>= 1;", spares_fn)
        self.assertIn("if (cap < 1) cap = 1;", spares_fn)

        up_cap_fn = _extract_fn(mtl, "static uint64_t up_pool_cap(void)")
        self.assertIn("if (cap > UP_BLOCK_SIZE && gov_mem_tight_now())", up_cap_fn)
        self.assertIn("cap >>= 1;", up_cap_fn)
        self.assertIn("if (cap < UP_BLOCK_SIZE) cap = UP_BLOCK_SIZE;", up_cap_fn)

    def test_up_mfx_trim_lru_keep_mru1_and_mtl_trim_wiring(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        lru_fn = _extract_fn(mtl, "static uint64_t up_mfx_trim_lru(uint64_t fence)")
        self.assertIn("if (atomic_load(&g_sub_open)) return 0;", lru_fn)
        self.assertIn("for (int i = 0; i < UP_MFX_SCALERS; i++)", lru_fn)
        self.assertIn("if (best < 0 || e->used > g_up_mfx[best].used) best = i;", lru_fn)
        self.assertIn("if (i == best) continue;", lru_fn)
        self.assertIn("defer_obj_unref(e->read)", lru_fn)
        self.assertIn("defer_obj_release(e->in)", lru_fn)
        self.assertIn("defer_obj_release(e->out)", lru_fn)
        self.assertIn("defer_obj_release(e->sc)", lru_fn)
        self.assertIn("defer_obj_at(e->sc, 0, fence)", lru_fn)

        trim_fn = _extract_fn(mtl, "static uint64_t mtl_trim_at(int level, uint64_t fence)")
        # Wave 48 static contract preserved + Tier 1 LRU trim invoked on foot
        self.assertIn("uint64_t bup_mfx = !foot ? up_mfx_trim(level, fence) : 0;", trim_fn)
        self.assertIn("if (foot) bup_mfx = up_mfx_trim_lru(fence);", trim_fn)

    def test_compact_hold_and_pm_kick_ok_arbitration(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        hold_fn = _extract_fn(mtl, "static const char *compact_hold(void)")
        idx_fixture = hold_fn.index("if (g_cpass_hold_test >= 0) return why[g_cpass_hold_test & 3];")
        idx_gov = hold_fn.index(
            "if (dm_gov_is_precooling() || (dm_gov_shield_flags() & (NX_GOV_SHIELD_BURST_BOOST | NX_GOV_SHIELD_COMPILE_STORM)) != 0u)"
        )
        self.assertLess(idx_fixture, idx_gov, "g_cpass_hold_test >= 0 must bypass Bowser hold for deterministic tests")

        kick_fn = _extract_fn(mtl, "static int pm_kick_ok(void)")
        self.assertIn("uint32_t max_kicks = PM_KICKS, max_inflight = PM_INFLIGHT;", kick_fn)
        self.assertIn("(dm_gov_shield_flags() & NX_GOV_SHIELD_COMPILE_STORM) != 0u || dm_gov_is_precooling()", kick_fn)
        self.assertIn("max_kicks = 2u;", kick_fn)
        self.assertIn("max_inflight = 2u;", kick_fn)

    def test_nvn_geometry_mesh_pso_telemetry(self) -> None:
        geo = NVN_GEOMETRY_INC.read_text(encoding="utf-8")

        mtk_pm = _extract_fn(geo, "static id<MTLRenderPipelineState> mtk_pm_pso(")
        self.assertIn("uint32_t inf_add = atomic_fetch_add(&g_pm_inflight, 1) + 1u;", mtk_pm)
        self.assertIn("dm_gov_note_pso_inflight(inf_add);", mtk_pm)
        self.assertIn("uint32_t prev = atomic_fetch_sub(&g_pm_inflight, 1);", mtk_pm)
        self.assertIn("dm_gov_note_pso_inflight(prev > 0u ? prev - 1u : 0u);", mtk_pm)

        mtk_sync = _extract_fn(geo, "static id<MTLRenderPipelineState> mtk_pso(")
        self.assertIn(
            "dm_gov_note_pso_compile((uint32_t)atomic_load_explicit(&g_pm_inflight, memory_order_relaxed));",
            mtk_sync,
        )


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11 harness runs on macOS")
class TestW57NvnPresentSweepsAndPsoArbNativeDarwin(unittest.TestCase):
    def test_dm_gov_abi_edr_taper_sweeps_lru_and_pso_arb(self) -> None:
        code = r'''
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static int gov_mem_tight_now(void) {
    if (!dm_gov_is_active()) return 0;
    uint32_t av = dm_gov_avail_mb();
    return (av > 0u && av < 2200u && dm_gov_fp_slope_mb() >= 20) || dm_gov_rec_free_cap(64) <= 32;
}

static int sim_pool_spares(int nominal) {
    int cap = nominal;
    if (cap > 1 && gov_mem_tight_now()) {
        cap >>= 1;
        if (cap < 1) cap = 1;
    }
    return cap;
}

static uint64_t sim_unw_idle_ns(void) {
    return gov_mem_tight_now() ? 1000000000ull : 3000000000ull;
}

static void sim_present_margin(double target_ts, double gpu_end) {
    if (target_ts > 0 && gpu_end > 0) {
        double margin_us_d = (target_ts - gpu_end) * 1e6;
        if (isfinite(margin_us_d)) {
            if (margin_us_d > 64000.0) margin_us_d = 64000.0;
            else if (margin_us_d < -64000.0) margin_us_d = -64000.0;
            dm_gov_note_present_margin_us((int32_t)llround(margin_us_d), 0u);
        }
    }
}

typedef struct { int populated; uint64_t used; uint64_t bytes; } sim_mfx_slot;

static uint64_t sim_up_mfx_trim_lru(sim_mfx_slot slots[4]) {
    int best = -1;
    for (int i = 0; i < 4; i++) {
        if (!slots[i].populated) continue;
        if (best < 0 || slots[i].used > slots[best].used) best = i;
    }
    if (best < 0) return 0;
    uint64_t freed = 0;
    for (int i = 0; i < 4; i++) {
        if (i == best || !slots[i].populated) continue;
        freed += slots[i].bytes;
        slots[i] = (sim_mfx_slot){0};
    }
    return freed;
}

static int sim_compact_hold(int hold_test) {
    if (hold_test >= 0) return hold_test & 3;
    if (dm_gov_is_precooling() || (dm_gov_shield_flags() & (NX_GOV_SHIELD_BURST_BOOST | NX_GOV_SHIELD_COMPILE_STORM)) != 0u)
        return 4;
    return 0;
}

static int sim_pm_kick_ok(uint32_t *kicks, uint32_t inflight) {
    uint32_t max_kicks = 8u, max_inflight = 8u;
    if ((dm_gov_shield_flags() & NX_GOV_SHIELD_COMPILE_STORM) != 0u || dm_gov_is_precooling()) {
        max_kicks = 2u;
        max_inflight = 2u;
    }
    if (*kicks >= max_kicks || inflight >= max_inflight) return 0;
    (*kicks)++;
    return 1;
}

int main(void) {
    // 1. Passthrough (active == 0)
    assert(dm_gov_is_active() == 0);
    assert(dm_gov_edr_headroom_cap(3.2f, 0) == 3.2f);
    assert(dm_gov_edr_headroom_cap(3.2f, 1) == 3.2f);
    assert(sim_pool_spares(16) == 16);
    assert(sim_pool_spares(64) == 64);
    assert(sim_unw_idle_ns() == 3000000000ull);
    assert(sim_compact_hold(-1) == 0);

    // 2. Non-FrameGen present_margin_us clamping & fg_120 == 0
    sim_present_margin(10.00425, 10.00000);
    assert(dm_gov_present_margin_us() == 4250);
    assert(atomic_load(&dm_gov_telem_line_.fg_120_active) == 0u);
    sim_present_margin(10.20000, 10.00000);
    assert(dm_gov_present_margin_us() == 64000);
    sim_present_margin(10.00000, 10.20000);
    assert(dm_gov_present_margin_us() == -64000);

    // 3. SDR-only EDR headroom cap vs native HDR10/scRGB passthrough
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.edr_cap_q8, 384u); // 1.5x
    assert(fabsf(dm_gov_edr_headroom_cap(3.0f, 0) - 1.5f) < 1e-6f);
    assert(fabsf(dm_gov_edr_headroom_cap(1.25f, 0) - 1.25f) < 1e-6f);
    assert(fabsf(dm_gov_edr_headroom_cap(3.0f, 1) - 3.0f) < 1e-6f);
    assert(fabsf(dm_gov_edr_headroom_cap(3.0f, 2) - 3.0f) < 1e-6f);

    // 4. Predictive slope unwire & spare pool acceleration
    atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 64);
    atomic_store(&dm_gov_telem_line_.avail_mb, 2000u);
    atomic_store(&dm_gov_telem_line_.fp_slope_mb, 10);
    assert(!gov_mem_tight_now());
    assert(sim_unw_idle_ns() == 3000000000ull);
    assert(sim_pool_spares(16) == 16);

    atomic_store(&dm_gov_telem_line_.fp_slope_mb, 25);
    assert(gov_mem_tight_now());
    assert(sim_unw_idle_ns() == 1000000000ull);
    assert(sim_pool_spares(16) == 8);
    assert(sim_pool_spares(64) == 32);
    assert(sim_pool_spares(2) == 1);
    assert(sim_pool_spares(1) == 1);
    assert(sim_pool_spares(0) == 0);

    atomic_store(&dm_gov_telem_line_.fp_slope_mb, 0);
    atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 32);
    assert(gov_mem_tight_now());
    assert(sim_unw_idle_ns() == 1000000000ull);

    // 5. up_mfx_trim_lru keep-MRU-1 behavior
    sim_mfx_slot slots[4] = {
        {1, 10, 16u << 20},
        {1, 42, 24u << 20},
        {1, 17, 16u << 20},
        {1, 31, 20u << 20},
    };
    uint64_t freed = sim_up_mfx_trim_lru(slots);
    assert(freed == ((16u + 16u + 20u) << 20));
    assert(slots[0].populated == 0);
    assert(slots[1].populated == 1 && slots[1].used == 42);
    assert(slots[2].populated == 0);
    assert(slots[3].populated == 0);
    assert(sim_up_mfx_trim_lru(slots) == 0); // single MRU slot stays intact

    // 6. compact_hold deterministic fixture guard + pm_kick_ok compile-storm/precool cap
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_COMPILE_STORM);
    assert(sim_compact_hold(0) == 0); // test fixture overrides governor
    assert(sim_compact_hold(2) == 2); // test fixture preserved
    assert(sim_compact_hold(-1) == 4); // real runtime holds on compile storm

    uint32_t kicks = 0;
    assert(sim_pm_kick_ok(&kicks, 0) == 1);
    assert(sim_pm_kick_ok(&kicks, 1) == 1);
    assert(sim_pm_kick_ok(&kicks, 1) == 0); // capped at 2 kicks
    kicks = 0;
    assert(sim_pm_kick_ok(&kicks, 2) == 0); // capped at 2 inflight

    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30); // precooling
    assert(dm_gov_is_precooling() == 1);
    assert(sim_compact_hold(-1) == 4);
    assert(sim_pm_kick_ok(&kicks, 2) == 0);

    // 7. Mesh PSO telemetry counters
    atomic_store(&dm_gov_telem_line_.pso_compiles, 0u);
    atomic_store(&dm_gov_telem_line_.burst_pulse, 0u);
    dm_gov_note_pso_inflight(3u);
    assert(atomic_load(&dm_gov_telem_line_.pso_inflight) == 3u);
    dm_gov_note_pso_compile(3u);
    assert(atomic_load(&dm_gov_telem_line_.pso_compiles) == 1u);
    assert(atomic_load(&dm_gov_telem_line_.burst_pulse) == 1u);
    dm_gov_note_pso_inflight(2u);
    assert(atomic_load(&dm_gov_telem_line_.pso_inflight) == 2u);

    puts("W57-3_NATIVE_OK");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w57_3_native_") as td:
            tmp = Path(td)
            src = tmp / "w57_3_test.c"
            exe = tmp / "w57_3_test"
            src.write_bytes(code.encode("utf-8"))
            cmd = [
                "clang",
                *STRICT_C11_FLAGS,
                f"-I{HOST_DIR}",
                str(src),
                "-lm",
                "-o",
                str(exe),
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, f"clang failed:\n{cc.stdout}\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, f"harness failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W57-3_NATIVE_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
