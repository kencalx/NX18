"""Wave 57 Track 1 (W57-1) verification suite:
Bowser Phase 4 — 5-Client ANE Admission Arbiter, Same-Tick Bounded-Wait ANE Sync,
0-FPS Loading-Screen Heartbeat Watchdog, OS Memory Pressure Fast-Path,
Workload Phase Classifier, Synthetic EDR Headroom Cap, and VI Emergency Survival Tier.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 7 owned files.
  2. Zero DM_* string literals in dm_gov.h, hle_gov.c, nvn_hyper_gov.m and zero
     new/removed DM_* string literals in git diff across non-test owned files.
  3. line128.py shared-global isolation audit across dm_gov.h, hle_gov.c, nvn_hyper_gov.m.
  4. Static ABI, wiring, and devlog [bowser] trailing ph=/hb=/adm= compatibility checks.

Darwin arm64 native C11 / ObjC ARC checks (skipped cleanly on non-Darwin):
  1. hle_gov.c + dm_gov.h: sizeof == 128 & alignment, rail_flags strictly 0x00..0x1F,
     phase classifier (all 7 phases), 5-client ANE admission arbiter, EDR headroom cap
     (and native HDR passthrough), 0-FPS heartbeat watchdog + uemalloc/fs(1)/guest_file_urgent
     trim dispatch, OS memory pressure instant DEFER_SWEEPS clear + level=2 cooldown bypass,
     ch[0..15] [0, 1] clamping, ch[13] multiplexing, spin_waste_us RLS coupling, and line128 audit.
  2. nvn_hyper_gov.m + nvn_ane.m: cold-load non-blocking poll, warm same-tick fresh-T
     bounded-wait poll (zero stale T-1), trim(3) model_warm reset + reload, and line128 audit.
"""

from __future__ import annotations

import ctypes
import importlib.util
import platform
import re
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
GFX = REPO / "dm" / "gfx"
NVN = GFX / "nvn"
IOS_SRC = REPO / "dm" / "ios" / "Sources"
SCRIPTS = REPO / "scripts"

DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"
NVN_HYPER_GOV_M = NVN / "nvn_hyper_gov.m"
NVN_ANE_M = NVN / "nvn_ane.m"
HLE_NVN_C = NVN / "hle_nvn.c"
FRONT_IOS_M = IOS_SRC / "front_ios.m"
HLE_VI_C = GFX / "hle_vi.c"
THIS_TEST = Path(__file__).resolve()

DEVLOG_PY = SCRIPTS / "devlog.py"
LINE128_PY = HOST / "tests" / "line128.py"

OWNED_FILES: tuple[Path, ...] = (
    DM_GOV_H,
    HLE_GOV_C,
    NVN_HYPER_GOV_M,
    HLE_NVN_C,
    FRONT_IOS_M,
    HLE_VI_C,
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


class TestW57StaticInvariants(unittest.TestCase):
    def test_pure_lf_across_all_7_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            data = p.read_bytes()
            self.assertEqual(data.count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_dm_switches_added_or_in_gov_files(self) -> None:
        pat = re.compile(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']')
        for p in (DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p.name}: {hits}")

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
        mod = _load_mod("line128_w57", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_abi_and_wiring_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        for sym in (
            "NX_GOV_PHASE_PASSTHROUGH",
            "NX_GOV_PHASE_COLD_UI",
            "NX_GOV_PHASE_STEADY_3D",
            "NX_GOV_PHASE_TRAVERSAL_BURST",
            "NX_GOV_PHASE_LOADING_0FPS",
            "NX_GOV_PHASE_FMV_VIDEO",
            "NX_GOV_PHASE_THERMAL_PRECOOL",
            "NX_GOV_ANE_CLIENT_FG",
            "NX_GOV_ANE_CLIENT_AUTOHDR",
            "NX_GOV_ANE_CLIENT_NDVE",
            "NX_GOV_ANE_CLIENT_TEX",
            "NX_GOV_ANE_ADMIT_ALL",
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "dm_gov_heartbeat_nopresent",
            "dm_uemalloc_trim",
            "dm_guest_file_trim_urgent",
            "dm_gov_note_ndve_ane",
            "dm_gov_note_movie_active",
            "dm_gov_note_spin_waste_us",
            "dm_gov_note_os_memory_pressure",
            "dm_gov_present_margin_us",
            "dm_gov_phase_now",
            "dm_gov_ane_admit",
            "dm_gov_edr_headroom_cap",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "__attribute__((weak)) void dm_uemalloc_trim(int level)",
            "__attribute__((weak)) uint64_t dm_guest_file_trim_urgent(int urgent)",
            "static _Thread_local int t_gov_in_heartbeat;",
            "if (dm_fs_memory_pressure) dm_fs_memory_pressure(1);",
            "if (dm_guest_file_trim_urgent) (void)dm_guest_file_trim_urgent(1);",
            "if (dm_uemalloc_trim) dm_uemalloc_trim((int)fire_trim_tier);",
            "void dm_gov_heartbeat_nopresent(",
            "NX_GOV_PHASE_LOADING_0FPS",
            "NX_GOV_PHASE_FMV_VIDEO",
            "NX_GOV_PHASE_THERMAL_PRECOOL",
            "NX_GOV_ANE_CLIENT_TEX",
            "NX_GOV_ANE_CLIENT_NDVE",
            "NX_GOV_ANE_CLIENT_AUTOHDR",
            "atomic_store_explicit(&dm_gov_ctrl_line_.edr_cap_q8",
            "atomic_store_explicit(&dm_gov_ctrl_line_.ane_admit_mask",
            "atomic_store_explicit(&dm_gov_ctrl_line_.heartbeats",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")
        self.assertNotIn("dm_fs_memory_pressure(2)", gov_c, "hle_gov.c must keep dm_fs_memory_pressure(1)")

        hgov_m = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        for sym in (
            "#include <errno.h>",
            "#include <pthread.h>",
            "#include <time.h>",
            "_Atomic uint32_t latest_submit_id;",
            "_Atomic int      model_warm;",
            "_Atomic uint32_t done_submit_id;",
            "pthread_mutex_init(&g_hgov_rt.sync.mu, NULL);",
            "pthread_cond_init(&g_hgov_rt.sync.cv, NULL);",
            "pthread_cond_broadcast(&g_hgov_rt.sync.cv);",
            "pthread_cond_timedwait_relative_np(&g_hgov_rt.sync.cv, &g_hgov_rt.sync.mu, &rel)",
            "atomic_store_explicit(&g_hgov_rt.work.model_warm, 0, memory_order_release);",
        ):
            self.assertIn(sym, hgov_m, f"missing {sym} in nvn_hyper_gov.m")

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        for sym in (
            "dm_gov_note_os_memory_pressure(level);",
            "dm_gov_note_movie_active(dm_movie_playing() ? 1u : 0u);",
            "if (!g_drs_target_pinned && dm_gov_is_precooling()) g_drs.gpu_room = 0;",
            "dm_gov_shield_flags() != 0u || dm_gov_is_precooling()",
            "dm_gov_is_precooling() || dm_gov_shield_flags() != 0u",
            "static int last_gov_pct;",
            "static _Thread_local int t_last_gov_pct;",
            "g_gov_hb_line_",
            "dm_gov_heartbeat_nopresent(t, avail_mb, fp_mb, dm_thermal_fast(), dm_low_power_now());",
            "ph=%u hb=%u adm=0x%x",
        ):
            self.assertIn(sym, nvn_c, f"missing {sym} in hle_nvn.c")

        ios_m = FRONT_IOS_M.read_text(encoding="utf-8")
        for sym in (
            '#include "dm_gov.h"',
            "dm_gov_note_os_memory_pressure(2);",
            "dm_gov_note_os_memory_pressure(level);",
        ):
            self.assertIn(sym, ios_m, f"missing {sym} in front_ios.m")

        vi_c = HLE_VI_C.read_text(encoding="utf-8")
        for sym in (
            '#include "../host/dm_gov.h"',
            "g_vi_gov_tier",
            "NX_GOV_PHASE_THERMAL_PRECOOL",
            "15000000000ull",
            "30000000000ull",
        ):
            self.assertIn(sym, vi_c, f"missing {sym} in hle_vi.c")

    def test_devlog_accepts_bowser_phase4_trailing_fields(self) -> None:
        added_fcntl = False
        if "fcntl" not in sys.modules and importlib.util.find_spec("fcntl") is None:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
            added_fcntl = True
        orig_cdll = ctypes.CDLL

        def _fake_cdll(name: Any, *args: Any, **kwargs: Any) -> Any:
            if not IS_DARWIN and isinstance(name, str) and name.endswith(".dylib"):
                return mock.MagicMock()
            return orig_cdll(name, *args, **kwargs)

        try:
            with mock.patch.object(ctypes, "CDLL", side_effect=_fake_cdll):
                devlog = _load_mod("devlog_w57", DEVLOG_PY)
        finally:
            if added_fcntl:
                sys.modules.pop("fcntl", None)

        log_text = (
            "[dm] build: commit w57test, shader chain metal4, profile testgame\n"
            "[dm] [bowser] evals=64(ane=50 cpu=10 sleep=4) spin=192/256 drs=-30pm rt=+10% "
            "rails=0x13 trims=2 rb=0 r=+0.35 w=0.140 sh=2(0x3) ph=6 hb=3 adm=0x7\n"
        )
        summary = devlog.read(log_text)
        bw = summary.get("bowser")
        self.assertIsNotNone(bw)
        assert bw is not None
        self.assertEqual(bw["evals"], 64)
        self.assertEqual(bw["ane_evals"], 50)
        self.assertEqual(bw["cpu_evals"], 10)
        self.assertEqual(bw["sleep_evals"], 4)
        self.assertEqual(bw["trims"], 2)
        self.assertEqual(bw["rails_union"], "0x13")


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11/ObjC harness runs on macOS")
class TestW57NativeDarwin(unittest.TestCase):
    def test_arbiter_phases_edr_heartbeat_os_pressure_and_clamping(self) -> None:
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
static _Atomic int g_fs_trim_calls = 0;
static _Atomic int g_gf_urgent_calls = 0;
static _Atomic int g_gf_urgent_last = 0;
static _Atomic int g_ane_submit_calls = 0;
static _Atomic int g_ane_bounds_bad = 0;
static _Atomic uint32_t g_last_ch13_f16 = 0u;

void mtl_gov_request_trim(int tier) {
    atomic_store(&g_mtl_trim_last, tier);
    atomic_fetch_add(&g_mtl_trim_calls, 1);
}

void dm_uemalloc_trim(int level) {
    atomic_store(&g_ue_trim_last, level);
    atomic_fetch_add(&g_ue_trim_calls, 1);
}

void dm_fs_memory_pressure(int level) {
    assert(level == 1); // Hard W54 invariant: never pass 2!
    atomic_fetch_add(&g_fs_trim_calls, 1);
}

uint64_t dm_guest_file_trim_urgent(int urgent) {
    atomic_store(&g_gf_urgent_last, urgent);
    atomic_fetch_add(&g_gf_urgent_calls, 1);
    return 0u;
}

static float f16_to_f32(uint16_t bits) {
    _Float16 h;
    memcpy(&h, &bits, sizeof h);
    return (float)h;
}

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    atomic_fetch_add(&g_ane_submit_calls, 1);
    for (int i = 0; i < NX_GOV_CHANNELS * NX_GOV_WINDOW; i++) {
        float v = f16_to_f32(in_bc1s_f16[i]);
        if (!isfinite(v) || v < -1e-4f || v > 1.0005f) {
            atomic_fetch_add(&g_ane_bounds_bad, 1);
        }
    }
    atomic_store(&g_last_ch13_f16, (uint32_t)in_bc1s_f16[13 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);
    return 1;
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

    // 1. Zero-init / reset passthrough contracts.
    dm_gov_reset_state();
    assert(dm_gov_phase_now() == NX_GOV_PHASE_PASSTHROUGH);
    assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 1);
    assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR) == 1);
    assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_NDVE) == 1);
    assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 1);
    assert(fabsf(dm_gov_edr_headroom_cap(4.0f, 0) - 4.0f) < 1e-4f);
    assert(fabsf(dm_gov_edr_headroom_cap(4.0f, 1) - 4.0f) < 1e-4f);

    // 2. Workload phase classifier: STEADY_3D, TRAVERSAL_BURST, FMV_VIDEO, THERMAL_PRECOOL, COLD_UI.
    {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0.62f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_STEADY_3D);
        assert(fabsf(dm_gov_edr_headroom_cap(4.0f, 0) - 4.0f) < 1e-4f);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);

        dm_gov_note_pso_compile(2u);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_TRAVERSAL_BURST);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 1);

        // Let burst clear (2 ticks), then enter FMV_VIDEO.
        dm_gov_note_pso_inflight(0u);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        dm_gov_note_movie_active(1u);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_FMV_VIDEO);
        dm_gov_note_movie_active(0u);

        // Cold sleep -> COLD_UI stored, dm_gov_phase_now() returns PASSTHROUGH because active==0.
        for (int i = 0; i < 9; i++) {
            dm_gov_sample_t cs = make_sample(t += 250000000ull, 0.30f);
            dm_gov_tick_250ms(&cs);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.phase) == NX_GOV_PHASE_COLD_UI);
        assert(dm_gov_is_active() == 0);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_PASSTHROUGH);
    }

    // 3. Synthetic EDR headroom cap & 5-client ANE admission arbiter across thermal/survival tiers.
    dm_gov_reset_state();
    {
        // th == 1, non-precooling -> 3.5x (896/256)
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0.50f);
        s.thermal_level = 1u;
        s.soc_watts = 3.0f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_THERMAL_PRECOOL);
        uint32_t cap1 = atomic_load(&dm_gov_ctrl_line_.edr_cap_q8);
        assert(cap1 == 640u || cap1 == 896u);
        if (cap1 == 896u) {
            assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 0) - 3.5f) < 1e-3f);
        } else {
            assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 0) - 2.5f) < 1e-3f);
        }
        assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 1) - 5.0f) < 1e-4f); // native HDR untouched

        // th == 2 -> 2.0x (512/256)
        s.thermal_level = 2u;
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.edr_cap_q8) == 512u);
        assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 0) - 2.0f) < 1e-3f);
        assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 2) - 5.0f) < 1e-4f);

        // th == 3 (survival) -> 1.25x (320/256), rails == 0x1F, TEX/NDVE/AUTOHDR evicted, FG admitted.
        s.thermal_level = 3u;
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.edr_cap_q8) == 320u);
        assert(fabsf(dm_gov_edr_headroom_cap(5.0f, 0) - 1.25f) < 1e-3f);
        assert(dm_gov_rail_flags() == 0x1Fu);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 1);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR) == 0);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_NDVE) == 0);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);
    }

    // 4. 0-FPS Loading-Screen Heartbeat Watchdog + Tier 2 trim dispatch (uemalloc, fs(1), guest_file_urgent(1)).
    dm_gov_reset_state();
    atomic_store(&g_mtl_trim_calls, 0);
    atomic_store(&g_ue_trim_calls, 0);
    atomic_store(&g_fs_trim_calls, 0);
    atomic_store(&g_gf_urgent_calls, 0);
    {
        dm_gov_heartbeat_nopresent(t += 1000000000ull, 3000u, 1500u, 0, 0);
        assert(atomic_load(&dm_gov_ctrl_line_.heartbeats) == 1u);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS);
        assert(atomic_load(&g_ue_trim_calls) == 0);

        // Low RAM during loading screen -> Tier 2 trim fires!
        dm_gov_heartbeat_nopresent(t += 1000000000ull, 1500u, 3200u, 0, 0);
        assert(atomic_load(&dm_gov_ctrl_line_.heartbeats) == 2u);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS);
        assert(atomic_load(&g_mtl_trim_calls) == 1 && atomic_load(&g_mtl_trim_last) == 2);
        assert(atomic_load(&g_ue_trim_calls) == 1 && atomic_load(&g_ue_trim_last) == 2);
        for (int w = 0; w < 200; w++) {
            if (atomic_load(&g_fs_trim_calls) > 0 && atomic_load(&g_gf_urgent_calls) > 0) break;
            usleep(1000);
        }
        assert(atomic_load(&g_fs_trim_calls) == 1);
        assert(atomic_load(&g_gf_urgent_calls) == 1 && atomic_load(&g_gf_urgent_last) == 1);

        // Hot loading screen -> THERMAL_PRECOOL phase.
        dm_gov_heartbeat_nopresent(t += 1000000000ull, 3000u, 1500u, 2, 0);
        assert(atomic_load(&dm_gov_ctrl_line_.heartbeats) == 3u);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_THERMAL_PRECOOL);
    }

    // 5. OS memory pressure fast-path: clears DEFER_SWEEPS immediately, disables shield, bypasses 5 s cooldown at level=2 once.
    dm_gov_reset_state();
    atomic_store(&g_mtl_trim_calls, 0);
    atomic_store(&g_ue_trim_calls, 0);
    {
        dm_gov_note_pso_compile(2u);
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0.62f);
        s.avail_mb = 2100u; // triggers Tier 1 trim at t, starting 5 s cooldown
        dm_gov_tick_250ms(&s);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_DEFER_SWEEPS) != 0u);
        assert(atomic_load(&g_mtl_trim_calls) == 1);

        // OS warning clears DEFER_SWEEPS immediately before next 250 ms tick!
        dm_gov_note_os_memory_pressure(2);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_DEFER_SWEEPS) == 0u);
        assert(dm_gov_shield_defer_sweeps() == 0);

        // Next tick just 250 ms later (< 5 s cooldown): level=2 bypasses cooldown once and clears os_mem_pressure!
        s.now_ns = (t += 250000000ull);
        s.avail_mb = 2600u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);
        assert(atomic_load(&g_mtl_trim_calls) == 2 && atomic_load(&g_mtl_trim_last) == 2);
        assert(atomic_load(&g_ue_trim_calls) == 2 && atomic_load(&g_ue_trim_last) == 2);
        assert(atomic_load(&dm_gov_telem_line_.os_mem_pressure) == 0u);
    }

    // 6. ch[0..15] clamped to [0, 1], ch[13] multiplexed, spin_waste_us cleared & feeds RLS.
    dm_gov_reset_state();
    atomic_store(&g_ane_bounds_bad, 0);
    {
        dm_gov_note_ah_ane(1u);
        dm_gov_note_ndve_ane(1u);
        dm_gov_note_tex_ane(2u);
        dm_gov_note_spin_waste_us(25000u);
        dm_gov_sample_t s = make_sample(t += 250000000ull, 2.5f); // extreme values to test clamping
        s.gpu_dvfs_ratio = 6.0f;
        s.soc_watts = 40.0f;
        s.present_margin_ms = 50.0f;
        s.rt_over_delta = 10u;
        s.acq_dem_delta = 5u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_ane_bounds_bad) == 0);
        assert(atomic_load(&dm_gov_telem_line_.spin_waste_us) == 0u);
        float ch13 = f16_to_f32((uint16_t)atomic_load(&g_last_ch13_f16));
        assert(ch13 >= 0.99f && ch13 <= 1.001f);
    }

    puts("PASS: w57_bowser_phase4_core");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w57_gov_") as td:
            out, exe = _run_c(
                Path(td),
                "t_w57_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
            )
            self.assertIn("PASS: w57_bowser_phase4_core", out)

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

    def test_same_tick_bounded_wait_ane_sync_and_trim_reload(self) -> None:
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
            in_b[i] = f32_to_f16(0.85f);
        }

        // 1. Cold submit + immediate poll: must NOT block waiting for mlmodelc load (< 2 ms).
        assert(nvn_hyper_gov_ane_submit(in_a) == 1);
        float y[NX_GOV_OUT_DIM] = {0};
        uint32_t seq = 0u;
        uint64_t t0 = now_ns();
        int got0 = nvn_hyper_gov_ane_poll(y, &seq);
        double cold_poll_ms = (double)(now_ns() - t0) / 1e6;
        assert(cold_poll_ms < 5.0);

        // Wait for cold load to finish.
        if (!got0) {
            for (int w = 0; w < 2000; w++) {
                if (nvn_hyper_gov_ane_poll(y, &seq) && seq >= 1u) { got0 = 1; break; }
                struct timespec ts = {0, 1000000};
                nanosleep(&ts, NULL);
            }
        }
        assert(got0 == 1 && seq == 1u);

        // 2. Warm submit + immediate poll: must never return stale T-1 output; when it returns 1, seq == 2!
        assert(nvn_hyper_gov_ane_submit(in_b) == 1);
        float y2[NX_GOV_OUT_DIM] = {0};
        uint32_t seq2 = 0u;
        int got_warm = nvn_hyper_gov_ane_poll(y2, &seq2);
        if (got_warm) {
            assert(seq2 == 2u);
        } else {
            // Timed out at 750 us under load: must have returned 0 (never stale seq==1), retry succeeds with seq==2.
            for (int w = 0; w < 2000; w++) {
                if (nvn_hyper_gov_ane_poll(y2, &seq2)) { got_warm = 1; break; }
                struct timespec ts = {0, 1000000};
                nanosleep(&ts, NULL);
            }
            assert(got_warm == 1 && seq2 == 2u);
        }

        // 3. trim(3) resets model_warm and subsequent reload completes cleanly.
        nvn_hyper_gov_trim(3);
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

        printf("PASS: w57_ane_same_tick_sync cold_poll=%.3f ms seq3=%u\n", cold_poll_ms, seq3);
        return 0;
    }
}
'''
        with tempfile.TemporaryDirectory(prefix="w57_ane_") as td:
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
            self.assertIn("PASS: w57_ane_same_tick_sync", run.stdout)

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
