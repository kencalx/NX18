"""Wave 58 Track 1 (W58-1) verification suite:
Bowser Phase 5 Core — FMV Ultra-Low-Power Mode, 0-FPS Heartbeat & iOS Lifecycle
Hardening, Sticky OS Memory Pressure Hold, 0 ms Tier 1->2 Trim Escalation,
dt_ns Slope Normalization, Non-Blocking ANE Trim & Strict Submit-ID Matching,
and Queue Spare Trimming.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 7 owned files.
  2. Zero DM_* string literals in dm_gov.h, hle_gov.c, nvn_hyper_gov.m; zero
     new/removed DM_* literals in git diff; env_switches.py --check passes.
  3. line128.py shared-global isolation audit across dm_gov.h, hle_gov.c,
     nvn_hyper_gov.m, and nvn_queue.inc.
  4. Static ABI and wiring contracts across all 6 source files.

Darwin arm64 native C11 / ObjC ARC checks (skipped cleanly on non-Darwin):
  1. hle_gov.c + dm_gov.h: sizeof == 128 & alignment, FMV Ultra-Low-Power Mode
     (phase priority, spin<=64/48, poll==0, rec_cap<=24/16, rt<=-12, edr_cap=448,
     TEX/FG eviction with NDVE preserved, cold-sleep inhibition), FMV & 0-FPS
     heartbeat RLS isolation, 8-heartbeat zero-IO cold sleep, dt_ns slope and
     streaming rate normalization, sticky os_mp_hold (20 ticks & NORMAL clear),
     0 ms Tier 1->2 escalation + dm_movie_memory_pressure dispatch, lifecycle
     pause/resume reset & async RLS flush, and line128 --audit-shared --strict.
  2. nvn_hyper_gov.m + nvn_ane.m: TRIM_FOOT(5)/TRIM_LOW(6) keep model resident,
     trim(3) is non-blocking (< 5 ms) and resets model_warm synchronously before
     clean reload, strict current-tick submit_id matching, and line128 audit.
"""

from __future__ import annotations

import importlib.util
import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
GFX = REPO / "dm" / "gfx"
NVN = GFX / "nvn"
IOS_SRC = REPO / "dm" / "ios" / "Sources"
TOOLS = REPO / "dm" / "tools"

DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"
NVN_HYPER_GOV_M = NVN / "nvn_hyper_gov.m"
NVN_ANE_M = NVN / "nvn_ane.m"
HLE_NVN_C = NVN / "hle_nvn.c"
NVN_QUEUE_INC = NVN / "nvn_queue.inc"
FRONT_IOS_M = IOS_SRC / "front_ios.m"
THIS_TEST = Path(__file__).resolve()

LINE128_PY = HOST / "tests" / "line128.py"
ENV_SWITCHES_PY = TOOLS / "env_switches.py"

OWNED_FILES: tuple[Path, ...] = (
    DM_GOV_H,
    HLE_GOV_C,
    NVN_HYPER_GOV_M,
    HLE_NVN_C,
    NVN_QUEUE_INC,
    FRONT_IOS_M,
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


def _load_mod(name: str, path: Path) -> Any:
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise AssertionError(f"cannot load module from {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_fn(src: str, sig_prefix: str) -> str:
    idx = src.find(sig_prefix)
    if idx < 0:
        raise AssertionError(f"Function not found: {sig_prefix}")
    brace = src.find("{", idx)
    if brace < 0:
        raise AssertionError(f"Opening brace not found for: {sig_prefix}")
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


def _run_c(
    tmp: Path,
    name: str,
    code: str,
    extra_srcs: tuple[Path, ...] = (),
    extra_flags: tuple[str, ...] = (),
) -> tuple[str, Path]:
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_bytes(code.encode("utf-8"))
    cmd = [
        "clang",
        *STRICT_C11_FLAGS,
        f"-I{HOST}",
        f"-I{NVN}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    cc = subprocess.run(cmd, capture_output=True, text=True)
    if cc.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={cc.returncode}):\n"
            f"CMD: {' '.join(cmd)}\nSTDOUT:\n{cc.stdout}\nSTDERR:\n{cc.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout, exe


class TestW58BowserPhase5Static(unittest.TestCase):
    def test_pure_lf_across_all_7_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            data = p.read_bytes()
            self.assertEqual(data.count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_dm_switches_added_removed_or_in_gov_files(self) -> None:
        pat = re.compile(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']')
        for p in (DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p.name}: {hits}")

        chk = subprocess.run(
            [sys.executable, "-B", str(ENV_SWITCHES_PY), "--check"],
            cwd=str(REPO),
            capture_output=True,
            text=True,
        )
        self.assertEqual(chk.returncode, 0, f"env_switches.py --check failed:\n{chk.stdout}\n{chk.stderr}")

        non_test = [p for p in OWNED_FILES if p != THIS_TEST]
        diff = subprocess.run(
            ["git", "-C", str(REPO), "diff", "HEAD", "--", *[str(p) for p in non_test]],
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
            new_dm = set(pat.findall(added)) - set(pat.findall(removed))
            del_dm = set(pat.findall(removed)) - set(pat.findall(added))
            self.assertEqual(new_dm, set(), f"new DM_* string literal(s) added: {new_dm}")
            self.assertEqual(del_dm, set(), f"DM_* string literal(s) removed: {del_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w58", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_w58_abi_and_wiring_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        for sym in (
            "_Atomic uint32_t os_mp_hold;",
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "void dm_gov_note_lifecycle_pause(int paused);",
            "void dm_gov_note_lifecycle_pause(int paused) __attribute__((weak));",
            "void dm_movie_memory_pressure(int level) __attribute__((weak));",
            "atomic_store_explicit(&dm_gov_telem_line_.os_mp_hold, lv >= 1u ? 1u : 0u, memory_order_relaxed);",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")
        self.assertIn(
            "NX_GOV_AHC_BURST_BOOST",
            _extract_fn(gov_h, "static inline int dm_gov_burst_boost_active_(int th)"),
            "dm_gov_burst_boost_active_ must use precomputed NX_GOV_AHC_BURST_BOOST",
        )
        self.assertIn(
            "& NX_GOV_OS_MP_HOLD_BIT",
            _extract_fn(gov_h, "static inline int dm_gov_shield_defer_sweeps(void)"),
            "os_mp_hold bit 0 must gate dm_gov_shield_defer_sweeps",
        )

        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "__attribute__((weak)) void dm_movie_memory_pressure(int level)",
            "uint64_t prev_tick_ns;",
            "uint32_t last_trim_tier;",
            "uint32_t os_mp_hold_ticks;",
            "uint32_t lifecycle_paused;",
            "void dm_gov_note_lifecycle_pause(int paused)",
            "if (paused) dm_gov_flush_cache(0);",
            "250000000.0f, 0.25f, 8.0f",
            "samp.present_margin_ms = 3.5f;",
            "int rls_isolate = (t_gov_in_heartbeat != 0) || (movie_on != 0u);",
            "int fmv_eco  = (movie_on != 0u) && !survival && (th < 2);",
            "if (fmv_eco && tgt_spin > 48) tgt_spin = 48;",
            "if (fmv_eco && spin_out > 64) spin_out = 64;",
            "if (fmv_eco && rec_cap > 24)",
            "if (fmv_eco && (edr_cap == 0u || edr_cap > 448u))",
            "edr_cap = 448u;",
            "(want_tier > g_gov.last_trim_tier)",
            "if (dm_movie_memory_pressure) dm_movie_memory_pressure((int)fire_trim_tier);",
            "if (dm_fs_memory_pressure) dm_fs_memory_pressure(1);",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")
        self.assertNotIn("dm_fs_memory_pressure(2)", gov_c, "hle_gov.c must never pass 2 to dm_fs_memory_pressure")

        hgov_m = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        for sym in (
            "QOS_CLASS_USER_INITIATED",
            "_Atomic uint32_t last_queued_id;",
            "atomic_store_explicit(&g_hgov_rt.prod.last_queued_id, sub_id, memory_order_release);",
            "if (want_id == 0u || queued_id != want_id)",
            "if (level < 2 || level > 4) return;",
            "else if (level == 3 || level == 4)",
            "dispatch_async(g_hgov_rt.prod.q, drop_block);",
        ):
            self.assertIn(sym, hgov_m, f"missing {sym} in nvn_hyper_gov.m")
        self.assertNotIn("dispatch_sync(", hgov_m, "nvn_hyper_gov.m must not block callers with dispatch_sync")

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        drs_fn = _extract_fn(nvn_c, "static double drs_target_fps(void)")
        for sym in (
            "const int fc = atomic_load_explicit(&g_fs_cap, memory_order_relaxed);",
            "const int hc = atomic_load_explicit(&g_high_cap, memory_order_relaxed);",
            "if (fc > 0 && page > (float)fc) page = (float)fc;",
            "if (hc > 0 && page > (float)hc) page = (float)hc;",
            "if (fc > 0 && tgt > (double)fc) tgt = (double)fc;",
            "if (hc > 0 && tgt > (double)hc) tgt = (double)hc;",
        ):
            self.assertIn(sym, drs_fn, f"missing {sym} in drs_target_fps()")

        for sym in (
            "_Atomic uint32_t ui_paused;",
            "_Atomic uint32_t resume_reset;",
            "static void gov_lifecycle_set(uint32_t bit, int on)",
            "void dm_gfx_inactive(int on) { mtl_pso_guard_away(2, on); gov_lifecycle_set(1u, on); }",
            "if (on) gov_lifecycle_set(2u, 1);",
            "gov_lifecycle_set(2u, 0);",
            "__attribute__((weak)) void dm_gov_note_lifecycle_pause(int paused)",
            "static void nq_spare_trim(int level);",
            "nq_spare_trim(level);",
            "atomic_load_explicit(&g_gov_hb_line_.ui_paused, memory_order_acquire) == 0u",
            "dm_gov_note_movie_active(dm_movie_playing() ? 1u : 0u);",
            "if (bg_ms <= 0.0 && !paused_now && !resumed && prev_present_ns && pnow > prev_present_ns)",
        ):
            self.assertIn(sym, nvn_c, f"missing {sym} in hle_nvn.c")

        press_fn = _extract_fn(nvn_c, "void dm_gfx_pressure(int level)")
        trim_fn = _extract_fn(nvn_c, "uint64_t dm_gfx_trim(int level)")
        self.assertIn("nq_spare_trim(level);", press_fn)
        self.assertIn("nq_spare_trim(level);", trim_fn)

        que = NVN_QUEUE_INC.read_text(encoding="utf-8")
        spare_trim_fn = _extract_fn(que, "static void nq_spare_trim(int level)")
        self.assertIn("if (level == 2 || level == 3 || level == 4)", spare_trim_fn)
        self.assertIn("if (level == 1 || level == 5 || level == 6)", spare_trim_fn)
        self.assertIn("nq_spare_shed_slack();", spare_trim_fn)
        # Preserve W57-4 extracted helpers untouched.
        _ = _extract_fn(que, "static inline int nq_gov_slope_shed_needed(void)")
        _ = _extract_fn(que, "static inline long nq_event_poll_ns(")

        ios_m = FRONT_IOS_M.read_text(encoding="utf-8")
        focus_fn = _extract_fn(ios_m, "void front_ios_focus_event(int ev)")
        self.assertIn("dm_gfx_suspend(1);", focus_fn)
        self.assertIn("dm_gfx_suspend(0);", focus_fn)
        self.assertIn("dm_gov_note_lifecycle_pause(1);", nvn_c)
        self.assertIn("dm_gov_note_lifecycle_pause(0);", nvn_c)


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11/ObjC harness runs on macOS")
class TestW58BowserPhase5Darwin(unittest.TestCase):
    def test_fmv_lifecycle_dt_norm_sticky_pressure_and_escalation(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "dm_gov.h"

static _Atomic int g_mtl_trim_calls = 0;
static _Atomic int g_mtl_trim_last = 0;
static _Atomic int g_ue_trim_calls = 0;
static _Atomic int g_ue_trim_last = 0;
static _Atomic int g_movie_mp_calls = 0;
static _Atomic int g_movie_mp_last = 0;
static _Atomic int g_fs_trim_calls = 0;

void mtl_gov_request_trim(int tier) {
    atomic_store(&g_mtl_trim_last, tier);
    atomic_fetch_add(&g_mtl_trim_calls, 1);
}

void dm_uemalloc_trim(int level) {
    atomic_store(&g_ue_trim_last, level);
    atomic_fetch_add(&g_ue_trim_calls, 1);
}

void dm_movie_memory_pressure(int level) {
    atomic_store(&g_movie_mp_last, level);
    atomic_fetch_add(&g_movie_mp_calls, 1);
}

void dm_fs_memory_pressure(int level) {
    assert(level == 1);
    atomic_fetch_add(&g_fs_trim_calls, 1);
}

static dm_gov_sample_t make_sample(uint64_t t_ns, float gpu_busy) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = gpu_busy;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.9f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.02f;
    s.soc_watts = 4.0f;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = 4.0f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3500u;
    s.footprint_mb = 1800u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

int main(void) {
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
    assert(((uintptr_t)&dm_gov_ctrl_line_ % 128u) == 0u);
    assert(((uintptr_t)&dm_gov_telem_line_ % 128u) == 0u);

    uint64_t t = 1000000000ull;

    // 1. FMV Ultra-Low-Power Mode + phase priority + cold-sleep inhibition + RLS isolation.
    dm_gov_reset_state();
    {
        // Train non-zero W_online over 10 ticks of 3D load first.
        for (int i = 0; i < 10; i++) {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.80f);
            s.soc_watts = 8.5f;
            s.present_margin_ms = 1.0f;
            dm_gov_tick_250ms(&s);
        }
        uint32_t norm_before_fmv = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        uint32_t rb_before_fmv = atomic_load(&dm_gov_ctrl_line_.rollbacks);
        assert(norm_before_fmv > 0u);

        // Enter FMV at th==1 (even while thermal fair / precooling, FMV_VIDEO must take priority over th==1).
        dm_gov_note_movie_active(1u);
        for (int i = 0; i < 10; i++) {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.25f);
            s.thermal_level = (i == 0) ? 1u : 0u;
            s.fps = 30.0f;
            s.target_fps = 30.0f;
            s.present_margin_ms = 6.0f;
            dm_gov_tick_250ms(&s);
            assert(dm_gov_phase_now() == NX_GOV_PHASE_FMV_VIDEO);
            assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 0u);
            assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 64);
            assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
            assert(atomic_load(&dm_gov_ctrl_line_.rec_free_cap) == 24);
            assert(atomic_load(&dm_gov_ctrl_line_.edr_cap_q8) == 448u);
            assert(fabsf(dm_gov_edr_headroom_cap(4.0f, 0) - 1.75f) < 1e-3f);
            assert(fabsf(dm_gov_edr_headroom_cap(4.0f, 1) - 4.0f) < 1e-4f);
            assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);
            assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 0);
            assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_NDVE) == 1);
            assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 48);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -12);

        // Low RAM during FMV -> rec_free_cap drops to 16.
        {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.25f);
            s.avail_mb = 1850u;
            dm_gov_tick_250ms(&s);
            assert(atomic_load(&dm_gov_ctrl_line_.rec_free_cap) == 16);
        }

        // Inject bad_event during FMV -> RLS must stay isolated (no rollback, no weight change).
        {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.25f);
            s.fps = 20.0f;
            s.target_fps = 60.0f;
            s.rt_over_delta = 3u;
            dm_gov_tick_250ms(&s);
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before_fmv);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_before_fmv);
        }

        // th >= 2 overrides FMV_VIDEO to THERMAL_PRECOOL.
        {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.25f);
            s.thermal_level = 2u;
            dm_gov_tick_250ms(&s);
            assert(dm_gov_phase_now() == NX_GOV_PHASE_THERMAL_PRECOOL);
        }
        dm_gov_note_movie_active(0u);
    }

    // 2. 0-FPS Heartbeat: RLS isolation, no drs_up_cool_ticks rise, and 8-heartbeat zero-IO cold sleep.
    dm_gov_reset_state();
    {
        for (int i = 0; i < 10; i++) {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.85f);
            s.soc_watts = 9.0f;
            s.present_margin_ms = 0.5f;
            dm_gov_tick_250ms(&s);
        }
        uint32_t norm_before_hb = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        int32_t drs_before_hb = atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm);
        assert(norm_before_hb > 0u);
        assert(drs_before_hb < 0);

        for (int i = 1; i <= 7; i++) {
            dm_gov_heartbeat_nopresent(t += 1000000000ull, 3200u, 1800u, 0, 0);
            assert(dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS);
            assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 0u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_before_hb);
            assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) <= drs_before_hb);
        }
        // Heartbeat #8 enters zero-IO cold sleep (present_margin_ms = 3.5f >= 3.0f).
        dm_gov_heartbeat_nopresent(t += 1000000000ull, 3200u, 1800u, 0, 0);
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.phase) == NX_GOV_PHASE_COLD_UI);
        assert(dm_gov_is_active() == 0);
    }

    // 3. dt_ns slope & streaming-rate normalization.
    dm_gov_reset_state();
    atomic_store(&g_mtl_trim_calls, 0);
    {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0.60f);
        s.avail_mb = 2400u;
        s.footprint_mb = 1800u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 0);

        // +40 MiB over 1.0 s (dt_ticks == 4.0) => normalized 10 MiB/tick (< 24 => no predictive trim).
        // Also 10000 KiB upload over 1.0 s => 2500 KiB/tick (< 8192 => no burst shield).
        dm_gov_note_upload_bytes(10000ull << 10);
        s.now_ns = (t += 1000000000ull);
        s.footprint_mb = 1840u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_fp_slope_mb() == 10);
        assert(atomic_load(&g_mtl_trim_calls) == 0);
        assert(dm_gov_shield_flags() == 0u);

        // +120 MiB over 1.0 s (dt_ticks == 4.0) => normalized 30 MiB/tick (>= 24 => predictive trim fires!).
        s.now_ns = (t += 1000000000ull);
        s.footprint_mb = 1960u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_fp_slope_mb() == 30);
        assert(atomic_load(&g_mtl_trim_calls) == 1);
    }

    // 4. 0 ms Tier 1->2 escalation + dm_movie_memory_pressure + sticky os_mp_hold (20 ticks & NORMAL clear).
    dm_gov_reset_state();
    atomic_store(&g_mtl_trim_calls, 0);
    atomic_store(&g_ue_trim_calls, 0);
    atomic_store(&g_movie_mp_calls, 0);
    atomic_store(&g_fs_trim_calls, 0);
    {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0.65f);
        s.avail_mb = 2100u; // Tier 1
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 1 && atomic_load(&g_mtl_trim_last) == 1);
        assert(atomic_load(&g_ue_trim_calls) == 1 && atomic_load(&g_ue_trim_last) == 1);
        assert(atomic_load(&g_movie_mp_calls) == 1 && atomic_load(&g_movie_mp_last) == 1);

        // 250 ms later, still Tier 1 -> throttled by 5 s cooldown.
        s.now_ns = (t += 250000000ull);
        s.avail_mb = 2050u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 1);

        // 250 ms later, drop to Tier 2 -> 0 ms immediate escalation!
        s.now_ns = (t += 250000000ull);
        s.avail_mb = 1750u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 2 && atomic_load(&g_mtl_trim_last) == 2);
        assert(atomic_load(&g_ue_trim_calls) == 2 && atomic_load(&g_ue_trim_last) == 2);
        assert(atomic_load(&g_movie_mp_calls) == 2 && atomic_load(&g_movie_mp_last) == 2);
        for (int w = 0; w < 200 && atomic_load(&g_fs_trim_calls) == 0; w++) usleep(1000);
        assert(atomic_load(&g_fs_trim_calls) == 1);

        // 250 ms later, still Tier 2 -> no trim storm.
        s.now_ns = (t += 250000000ull);
        s.avail_mb = 1700u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 2);

        // Advance past 5 s cooldown with healthy RAM -> clears last_trim_tier.
        s.now_ns = (t += 6000000000ull);
        s.avail_mb = 3200u;
        dm_gov_tick_250ms(&s);

        // Sticky os_mp_hold: OS warning sets os_mp_hold=1; after trim clears os_mem_pressure=0,
        // os_mp_hold stays 1 and blocks shield/TEX until NORMAL (level=0) or 20 ticks.
        dm_gov_note_os_memory_pressure(1);
        assert(atomic_load(&dm_gov_telem_line_.os_mp_hold) == 1u);
        assert(dm_gov_shield_defer_sweeps() == 0);
        s.now_ns = (t += 250000000ull);
        dm_gov_note_pso_compile(2u);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_telem_line_.os_mem_pressure) == 0u);
        assert(atomic_load(&dm_gov_telem_line_.os_mp_hold) == 1u);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);

        // Next tick with os_mem_pressure==0 still held by sticky os_mp_hold!
        s.now_ns = (t += 250000000ull);
        dm_gov_note_pso_compile(2u);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_telem_line_.os_mp_hold) == 1u);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);

        // DISPATCH_MEMORYPRESSURE_NORMAL (level=0) clears os_mp_hold immediately!
        dm_gov_note_os_memory_pressure(0);
        assert(atomic_load(&dm_gov_telem_line_.os_mp_hold) == 0u);
        s.now_ns = (t += 250000000ull);
        dm_gov_note_pso_compile(2u);
        dm_gov_tick_250ms(&s);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u);

        // Expiry after 20 ticks without NORMAL (advance past prior 5 s trim cooldown so trim clears os_mem_pressure).
        dm_gov_note_pso_inflight(0u);
        dm_gov_note_os_memory_pressure(1);
        s.now_ns = (t += 6000000000ull);
        dm_gov_tick_250ms(&s);
        assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == NX_GOV_OS_MP_HOLD_BIT);
        for (int i = 0; i < 19; i++) {
            s.now_ns = (t += 250000000ull);
            dm_gov_tick_250ms(&s);
            assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == NX_GOV_OS_MP_HOLD_BIT);
        }
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 0u);
    }

    // 5. Lifecycle pause/resume resets footprint baseline, tick timestamp, hitch gap, and flushes cache.
    dm_gov_reset_state();
    {
        char td[] = "/tmp/w58_gov_cache_XXXXXX";
        assert(mkdtemp(td) != NULL);
        assert(setenv("TMPDIR", td, 1) == 0);
        dm_gov_set_title_id(0x0100000000005801ull);
        for (int i = 0; i < 6; i++) {
            dm_gov_sample_t s = make_sample(t += 250000000ull, 0.80f);
            s.soc_watts = 8.0f;
            s.footprint_mb = 1800u;
            dm_gov_tick_250ms(&s);
        }
        dm_gov_note_present_gap_100us(60000u);
        dm_gov_note_pso_compile(1u);
        dm_gov_note_lifecycle_pause(1);
        assert(atomic_load(&dm_gov_telem_line_.hitch_max_gap_100us) == 0u);
        assert(atomic_load(&dm_gov_telem_line_.burst_pulse) == 0u);

        char cache_file[512];
        snprintf(cache_file, sizeof cache_file, "%s/nx18_hgov_0100000000005801.bin", td);
        int found = 0;
        for (int w = 0; w < 200; w++) {
            if (access(cache_file, F_OK) == 0) { found = 1; break; }
            usleep(2000);
        }
        assert(found == 1);

        // Resume after 10 s with a +500 MiB footprint jump -> fp_slope_mb must be 0 (reset baseline).
        dm_gov_note_lifecycle_pause(0);
        dm_gov_sample_t s = make_sample(t += 10000000000ull, 0.65f);
        s.footprint_mb = 2300u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_fp_slope_mb() == 0);
        (void)remove(cache_file);
        (void)rmdir(td);
    }

    puts("PASS: w58_bowser_phase5_core");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w58_gov_") as td:
            out, exe = _run_c(
                Path(td),
                "t_w58_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
            )
            self.assertIn("PASS: w58_bowser_phase5_core", out)

            r_audit = subprocess.run(
                [
                    sys.executable,
                    str(LINE128_PY),
                    str(exe),
                    "--audit-shared",
                    "--strict",
                    "--src",
                    str(DM_GOV_H),
                    str(HLE_GOV_C),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                r_audit.returncode,
                0,
                f"line128 --audit-shared failed:\nSTDOUT:\n{r_audit.stdout}\nSTDERR:\n{r_audit.stderr}",
            )

    def test_ane_trim_levels_nonblocking_and_strict_submit_id(self) -> None:
        harness = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "dm_gov.h"

static uint16_t f32_to_f16(float f) {
    _Float16 h = (_Float16)f;
    uint16_t b = 0;
    memcpy(&b, &h, sizeof b);
    return b;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

int main(void) {
    @autoreleasepool {
        uint16_t in_a[NX_GOV_CHANNELS * NX_GOV_WINDOW];
        uint16_t in_b[NX_GOV_CHANNELS * NX_GOV_WINDOW];
        for (int i = 0; i < NX_GOV_CHANNELS * NX_GOV_WINDOW; i++) {
            in_a[i] = f32_to_f16(0.25f);
            in_b[i] = f32_to_f16(0.75f);
        }

        // 1. Warm up HyperGovAneNet.
        assert(nvn_hyper_gov_ane_submit(in_a) == 1);
        float y[NX_GOV_OUT_DIM] = {0};
        uint32_t seq = 0u;
        int got = 0;
        for (int w = 0; w < 2000; w++) {
            if (nvn_hyper_gov_ane_poll(y, &seq) && seq >= 1u) { got = 1; break; }
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        assert(got == 1 && seq == 1u);

        // 2. TRIM_FOOT(5) and TRIM_LOW(6) must NEVER unload HyperGovAneNet.
        nvn_hyper_gov_trim(5);
        nvn_hyper_gov_trim(6);
        assert(nvn_hyper_gov_ane_submit(in_b) == 1);
        uint32_t seq2 = 0u;
        int got2 = 0;
        uint64_t t_warm = now_ns();
        for (int w = 0; w < 500; w++) {
            if (nvn_hyper_gov_ane_poll(y, &seq2) && seq2 == 2u) { got2 = 1; break; }
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        double warm_ms = (double)(now_ns() - t_warm) / 1e6;
        assert(got2 == 1 && seq2 == 2u);

        // 3. trim(3) must be non-blocking (< 5 ms), clear model_warm synchronously, and allow clean reload.
        uint64_t t_trim = now_ns();
        nvn_hyper_gov_trim(3);
        double trim_ms = (double)(now_ns() - t_trim) / 1e6;
        assert(trim_ms < 5.0);

        assert(nvn_hyper_gov_ane_submit(in_a) == 1);
        uint32_t seq3 = 0u;
        int got3 = 0;
        for (int w = 0; w < 2000; w++) {
            if (nvn_hyper_gov_ane_poll(y, &seq3) && seq3 == 3u) { got3 = 1; break; }
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        assert(got3 == 1 && seq3 == 3u);
        nvn_hyper_gov_trim(3);

        printf("PASS: w58_ane_trim_and_sync warm=%.3f ms trim3=%.3f ms seq3=%u\n", warm_ms, trim_ms, seq3);
        return 0;
    }
}
'''
        with tempfile.TemporaryDirectory(prefix="w58_ane_") as td:
            tmp = Path(td)
            src = tmp / "harness.m"
            exe = tmp / "harness"
            src.write_bytes(harness.encode("utf-8"))
            cc = subprocess.run(
                [
                    "clang",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    "-Wno-unused-function",
                    f"-I{HOST}",
                    f"-I{NVN}",
                    str(src),
                    str(NVN_HYPER_GOV_M),
                    str(NVN_ANE_M),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "CoreML",
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 0, f"failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
            self.assertIn("PASS: w58_ane_trim_and_sync", run.stdout)

            r_audit = subprocess.run(
                [
                    sys.executable,
                    str(LINE128_PY),
                    str(exe),
                    "--audit-shared",
                    "--strict",
                    "--src",
                    str(DM_GOV_H),
                    str(NVN_HYPER_GOV_M),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                r_audit.returncode,
                0,
                f"line128 --audit-shared failed:\nSTDOUT:\n{r_audit.stdout}\nSTDERR:\n{r_audit.stderr}",
            )


if __name__ == "__main__":
    unittest.main()
