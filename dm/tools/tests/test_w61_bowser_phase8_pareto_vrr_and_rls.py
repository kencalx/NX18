"""Wave 61 Track 1 (W61-1): Bowser Phase 8 — Causal RLS (w > 0), mJ/frame Pareto Envelope,
ProMotion 40/48/80 Hz VRR & Persistence v3 verification suite.
"""
from __future__ import annotations

import importlib.util
import os
import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_HYPER_GOV_M = NVN_DIR / "nvn_hyper_gov.m"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
NVN_FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
PSO_GUARD_TEST = REPO / "dm" / "ios" / "tests" / "test_pso_guard_wiring.py"
THIS_TEST = Path(__file__).resolve()
ENV_SWITCHES_PY = REPO / "dm" / "tools" / "env_switches.py"
LINE128_PY = HOST_DIR / "tests" / "line128.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_NVN_C,
    NVN_HYPER_GOV_M,
    NVN_FRAMEGEN_INC,
    PSO_GUARD_TEST,
    THIS_TEST,
)

IS_DARWIN = platform.system() == "Darwin"


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_fn(src: str, header: str) -> str:
    pos = 0
    while True:
        idx = src.index(header, pos)
        semi = src.find(";", idx + len(header))
        brace = src.find("{", idx + len(header))
        if brace == -1:
            raise AssertionError(f"unclosed function: {header}")
        if semi != -1 and semi < brace:
            pos = semi + 1
            continue
        depth = 0
        for k in range(brace, len(src)):
            ch = src[k]
            if ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return src[brace : k + 1]
        raise AssertionError(f"unclosed function: {header}")


def _run_c(
    td: Path,
    name: str,
    code: str,
    extra_srcs: tuple[Path, ...] = (),
    extra_flags: tuple[str, ...] = (),
    env: dict[str, str] | None = None,
) -> tuple[str, Path]:
    src = td / f"{name}.c"
    exe = td / name
    src.write_text(code, encoding="utf-8", newline="\n")
    cmd = [
        "clang",
        "-std=gnu11",
        "-O2",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-Wno-unused-function",
        f"-I{HOST_DIR}",
        str(src),
        *[str(p) for p in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    comp = subprocess.run(cmd, capture_output=True, text=True)
    if comp.returncode != 0:
        raise AssertionError(
            f"compile {name} failed:\nCMD: {' '.join(cmd)}\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60, env=env)
    if run.returncode != 0:
        raise AssertionError(
            f"run {name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout, exe


class TestW61BowserPhase8Static(unittest.TestCase):
    def test_pure_lf_across_all_7_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        chk = subprocess.run(
            [sys.executable, "-B", str(ENV_SWITCHES_PY), "--check"],
            cwd=str(REPO),
            capture_output=True,
            text=True,
        )
        self.assertEqual(chk.returncode, 0, f"env_switches.py --check failed:\n{chk.stdout}\n{chk.stderr}")

        pat = re.compile(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']')
        for p in (DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p.name}: {hits}")

        non_test = [p for p in OWNED_FILES if p not in (THIS_TEST, PSO_GUARD_TEST)]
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
            self.assertEqual(new_dm, set(), f"new DM_* literal(s) added: {new_dm}")
            self.assertEqual(del_dm, set(), f"DM_* literal(s) removed: {del_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w61", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_dm_gov_h_phase8_abi_and_macros(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        # Strictly 5 rail bits (0x00..0x1F)
        self.assertNotIn("1u << 5", gov_h)
        for sym in (
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "NX_GOV_AHC_STEADY_1HZ    = 1u << 10",
            "NX_GOV_AHC_CADENCE_SHIFT = 16u",
            "NX_GOV_AHC_CADENCE_MASK  = 0xFFu << 16",
            "#define NX_GOV_AHC_STEADY_1HZ    NX_GOV_AHC_STEADY_1HZ",
            "#define NX_GOV_AHC_CADENCE_SHIFT NX_GOV_AHC_CADENCE_SHIFT",
            "#define NX_GOV_AHC_CADENCE_MASK  NX_GOV_AHC_CADENCE_MASK",
            "#define NX_GOV_CADENCE_API       1",
            "#define NX_GOV_AUDIO_RT_TELEM   1",
            "static inline void dm_gov_note_audio_rt_telemetry(uint8_t load_q8, uint8_t spatial_tier, int surr_active)",
            "static inline uint8_t dm_gov_audio_rt_load_q8(void)",
            "static inline uint32_t dm_gov_cadence_target_hz(void)",
            "static inline int dm_gov_steady_1hz(void)",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        pc_fn = _extract_fn(gov_h, "static inline int dm_gov_is_precooling(void)")
        self.assertIn("NX_GOV_PHASE_THERMAL_PRECOOL", pc_fn)
        self.assertIn("NX_GOV_PHASE_PASSTHROUGH", pc_fn)
        self.assertIn("therm_pressure_q10", pc_fn)

        sa_fn = _extract_fn(gov_h, "static inline int dm_gov_spatial_audio_tier(")
        self.assertIn("dm_gov_audio_rt_load_q8() >= 185u", sa_fn)

        bb_fn = _extract_fn(gov_h, "static inline int dm_gov_burst_boost_active_(int th)")
        self.assertIn("NX_GOV_AHC_BURST_BOOST", bb_fn)
        ds_fn = _extract_fn(gov_h, "static inline int dm_gov_shield_defer_sweeps(void)")
        self.assertIn("& NX_GOV_OS_MP_HOLD_BIT", ds_fn)

    def test_hle_gov_c_phase8_contracts(self) -> None:
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "NX_GOV_CACHE_VERSION      = 2u",
            "NX_GOV_CACHE_VERSION_V3   = 3u",
            "_Static_assert(sizeof(gov_cache_blob_t) < 256",
            "_Static_assert(sizeof(gov_cache_blob_t) == 208",
            "_Static_assert(sizeof(gov_cache_blob_v3_t) == 784",
            "gov_sustain_watts(",
            "gov_effective_watts(",
            "DISPATCH_QUEUE_SERIAL",
            "nx18.bowser.cache.io",
            "g_gov.evals < 32u",
            "gov_clampf(pv, 0.15f, 4.0f)",
            "(s->rt_over_delta >= 2u && (present_margin_ms < -0.5f || rt_fps_distress))",
            "if (!rls_isolate && hard_bad_event",
            "g_gov.W_online[i][j] *= 0.25f;",
            "g_gov.prev_restrictive = (drs_out <= -25 || rt_out <= -5 || spin_out < 96) ? 1u : 0u;",
            "else if (th >= 1 || g_gov.precool_active)",
            "g_gov.ah_late_streak",
            "g_gov.ah_clear_streak",
            "NX_GOV_AHC_STEADY_1HZ",
            "NX_GOV_AHC_CADENCE_SHIFT",
            "fminf(5.0f, 0.30f * period_ms)",
            "audio_rt_load >= 185u",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")
        self.assertNotIn("else if (th >= 1 || drs_out <= -25 || g_gov.precool_active)", gov_c)

    def test_nvn_hyper_gov_hle_nvn_and_framegen_contracts(self) -> None:
        hgov_m = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        trim_fn = _extract_fn(hgov_m, "void nvn_hyper_gov_trim(int level)")
        self.assertIn("level == 6 && dm_gov_is_cold_sleeping()", trim_fn)
        self.assertNotIn("dispatch_sync(", hgov_m)

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        dev_init = _extract_fn(nvn_c, "NVN(nvnDeviceInitialize, NVNboolean, NVNdevice *d, const NVNdeviceBuilder *b)")
        self.assertIn("dm_gov_set_title_id", dev_init)
        game_fps = _extract_fn(nvn_c, "int nvn_game_fps(void)")
        self.assertIn("dm_gov_cadence_target_hz()", game_fps)
        self.assertIn("cad == 40u || cad == 48u", game_fps)

        fg_inc = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")
        interp_fn = _extract_fn(fg_inc, "static id<MTL4FXFrameInterpolator> fg_interp_for(")
        self.assertIn("dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0)", interp_fn)
        self.assertIn("nx18.framegen.make", interp_fn)
        self.assertIn("static inline int fg_vrr_mid_target(int tgt)", fg_inc)


@unittest.skipUnless(IS_DARWIN, "native Darwin C11/ObjC harness runs on macOS")
class TestW61BowserPhase8Runtime(unittest.TestCase):
    def test_causal_rls_pareto_vrr_hysteresis_steady_and_cache_v3(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#if !defined(_WIN32)
#include <unistd.h>
#endif
#include "dm_gov.h"

static _Atomic uint32_t g_pkg_hash = 0x61616161u;
static _Atomic int g_ane_mode = 0;
static _Atomic int g_ane_submits = 0;
static _Atomic uint32_t g_ane_seq = 0u;

uint32_t nvn_hyper_gov_pkg_hash32(void) { return atomic_load(&g_pkg_hash); }

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    atomic_fetch_add(&g_ane_submits, 1);
    if (atomic_load(&g_ane_mode) != 0) {
        atomic_fetch_add(&g_ane_seq, 1u);
    }
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (atomic_load(&g_ane_mode) == 0) return 0;
    for (int j = 0; j < NX_GOV_LATENT; j++) out_y12[j] = 0.25f;
    out_y12[8] = -0.10f;
    out_y12[9] = 0.05f;
    out_y12[10] = 0.15f;
    out_y12[11] = 0.30f;
    *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    return nvn_hyper_gov_ane_poll(out_y12, out_seq);
}

static dm_gov_sample_t mk_sample(uint64_t t_ns, float gpu_busy, float watts) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = gpu_busy;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.8f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.02f;
    s.soc_watts = watts;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = 2.5f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3200u;
    s.footprint_mb = 1800u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

static int wait_file_size(const char *path) {
    struct stat st;
    for (int i = 0; i < 400; i++) {
        if (stat(path, &st) == 0 && st.st_size > 0) return (int)st.st_size;
#if !defined(_WIN32)
        usleep(1000);
#endif
    }
    return -1;
}

static int wait_norm_gt(uint32_t min_q10) {
    for (int i = 0; i < 400; i++) {
        if (atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > min_q10) return 1;
#if !defined(_WIN32)
        usleep(1000);
#endif
    }
    return 0;
}

int main(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "ctrl line must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "telem line must be 128 B");
#ifndef NX_GOV_CADENCE_API
#error "NX_GOV_CADENCE_API must be defined"
#endif
#ifndef NX_GOV_AUDIO_RT_TELEM
#error "NX_GOV_AUDIO_RT_TELEM must be defined"
#endif
#ifndef NX_GOV_AHC_STEADY_1HZ
#error "NX_GOV_AHC_STEADY_1HZ must be defined"
#endif
#ifndef NX_GOV_AHC_CADENCE_SHIFT
#error "NX_GOV_AHC_CADENCE_SHIFT must be defined"
#endif
#ifndef NX_GOV_AHC_CADENCE_MASK
#error "NX_GOV_AHC_CADENCE_MASK must be defined"
#endif

    uint64_t t = 1000000000ull;

    // 1. Causal RLS: normal p90 rt_over_delta >= 2 at positive margin & rt_out >= 0 must NOT wipe w!
    dm_gov_reset_state();
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 20; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.78f, 4.2f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm_p90 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_p90 > 10u);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    assert(dm_gov_scene_bucket() == 2u);

    // Exogenous PSO transition with rt_over_delta + negative margin must be isolated (!rls_isolate -> 0 rollback).
    dm_gov_note_pso_compile(2u);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 5.0f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_p90);
    }
    dm_gov_note_pso_inflight(0u);

    // Causal rt_over_delta >= 2 at negative margin (-1.5 ms) with acq_dem_delta==0 -> partial decay (not full 0 wipe).
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 5.0f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
        uint32_t after_partial = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        assert(after_partial > 0u && after_partial < norm_p90);
    }

    // 2. th == 0 GPU headroom shedding (drs_out <= -25) must stay STEADY_3D & dm_gov_is_precooling() == 0!
    dm_gov_reset_state();
    for (int i = 0; i < 4; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.92f, 3.5f);
        s.present_margin_ms = 1.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) <= -25);
    assert(dm_gov_phase_now() == NX_GOV_PHASE_STEADY_3D);
    assert(dm_gov_is_precooling() == 0);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_FULL);

    // Legacy synthetic test compatibility: phase == 0 && drs <= -25 still returns precooling == 1.
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_PASSTHROUGH);
    assert(dm_gov_is_precooling() == 1);

    // 3. Auto-HDR step-aside hysteresis (3 ticks < -1.0 ms, instant <= -3.5 ms, 4 ticks clear, mild cadence 8).
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.72f, 3.8f);
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        assert(dm_gov_autohdr_cadence() == 8u);

        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);

        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);

        // 3 clean ticks hold step-aside, 4th clean tick clears it.
        for (int k = 1; k <= 4; k++) {
            s.now_ns = (t += 250000000ull);
            s.present_margin_ms = 2.5f;
            dm_gov_tick_250ms(&s);
            if (k < 4) assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
            else assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        }

        // Severe single-tick <= -3.5 ms trips immediately.
        s.now_ns = (t += 250000000ull);
        s.present_margin_ms = -3.8f;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
    }

    // 4. iPhone Pareto mJ/shown_frame reward (fg_120_active doubles shown frames -> strictly higher reward)
    //    and synthetic GPU watt boost when soc_watts < 2.8 & gpu_busy > 0.5 on 2-P-core iPhone.
    dm_gov_reset_state();
    int32_t r_60 = 0, r_120 = 0, r_lo_gpu = 0, r_hi_gpu = 0;
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.70f, 4.4f);
        s.fg_120_active = 0u;
        dm_gov_tick_250ms(&s);
        r_60 = atomic_load(&dm_gov_ctrl_line_.reward_q10);

        dm_gov_reset_state();
        s.now_ns = (t += 250000000ull);
        s.fg_120_active = 1u;
        dm_gov_tick_250ms(&s);
        r_120 = atomic_load(&dm_gov_ctrl_line_.reward_q10);
        assert(r_120 > r_60);

        dm_gov_reset_state();
        dm_gov_sample_t s1 = mk_sample(t += 250000000ull, 0.45f, 2.0f);
        dm_gov_tick_250ms(&s1);
        r_lo_gpu = atomic_load(&dm_gov_ctrl_line_.reward_q10);

        dm_gov_reset_state();
        dm_gov_sample_t s2 = mk_sample(t += 250000000ull, 0.90f, 2.0f);
        dm_gov_tick_250ms(&s2);
        r_hi_gpu = atomic_load(&dm_gov_ctrl_line_.reward_q10);
        assert(r_hi_gpu < r_lo_gpu);
    }

    // 5. 1 Hz Steady ANE Downshift (reuses cached y12 3 of 4 ticks after >= 12 steady ticks; wakes on delta > 0.03 or th >= 1).
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1);
    atomic_store(&g_ane_submits, 0);
    for (int i = 0; i < 13; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 3.6f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_steady_1hz() == 1);
    int sub_before = atomic_load(&g_ane_submits);
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 3.6f);
        dm_gov_tick_250ms(&s);
    }
    int sub_steady = atomic_load(&g_ane_submits) - sub_before;
    assert(sub_steady == 2); // Exactly 1 in 4 ticks (2 of 8)
    assert(dm_gov_steady_1hz() == 1);

    // Thermal rise wakes immediately to 4 Hz.
    {
        int sub_w0 = atomic_load(&g_ane_submits);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 3.6f);
        s.thermal_level = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_ane_submits) == sub_w0 + 1);
        assert(dm_gov_steady_1hz() == 0);
    }
    atomic_store(&g_ane_mode, 0);

    // 6. ProMotion VRR Intermediate Cadence (48 Hz & 40 Hz) + 120 Hz quality_boost.
    dm_gov_reset_state();
    for (int i = 0; i < 5; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 4.8f);
        s.gpu_dvfs_ratio = 1.9f;
        s.low_power = 1u;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 48u);
    assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    assert(dm_gov_autohdr_cadence() <= 8u);

    for (int i = 0; i < 5; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 5.2f);
        s.gpu_dvfs_ratio = 2.35f;
        s.thermal_level = 2u;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);

    // 120 Hz ProMotion quality_boost at 3.0 ms margin (>= 0.30 * 8.33 ms = 2.5 ms).
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.40f, 2.5f);
        s.fps = 120.0f;
        s.target_fps = 120.0f;
        s.present_margin_ms = 3.0f;
        s.fg_120_active = 0u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_quality_boost() == 1);
        assert(dm_gov_autohdr_cadence() == 1u);
    }

    // 7. Audio RT telemetry packed in bits 8..19 of os_mp_hold (does NOT trip os_mp_hold bit 0, boosts RT, steers spatial LIGHT).
    dm_gov_reset_state();
    dm_gov_note_audio_rt_telemetry(200u, 0u, 1);
    assert(dm_gov_audio_rt_load_q8() == 200u);
    assert(dm_gov_audio_rt_surr_active() == 1);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 0u);
    dm_gov_note_pso_compile(2u);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.62f, 3.4f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_shield_defer_sweeps() == 1); // Audio telemetry must NOT trip os_mp_hold!
        assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) > 0);
    }
    // Setting and clearing OS memory pressure bit 0 preserves bits 8..19 audio telemetry!
    dm_gov_note_os_memory_pressure(1);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 1u);
    assert(dm_gov_audio_rt_load_q8() == 200u);
    dm_gov_note_os_memory_pressure(0);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 0u);
    assert(dm_gov_audio_rt_load_q8() == 200u);

    // 8. Persistence Cache v3 (W_ctx[4][4][9] = 784 B) save/reload + early-tick merge!
    const char *td = getenv("TMPDIR");
    assert(td != NULL);
    const uint64_t tid = 0x0100616100008000ull;
    dm_gov_reset_state();
    dm_gov_set_title_id(tid);
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 18; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.82f, 5.4f);
        s.present_margin_ms = 1.2f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 2u);
    uint32_t norm_v3 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_v3 > 15u);
    dm_gov_flush_cache(1);

    char cpath[512];
    snprintf(cpath, sizeof cpath, "%s/nx18_hgov_%016llx.bin", td, (unsigned long long)tid);
    int fsz = wait_file_size(cpath);
    assert(fsz == 784);

    // Reload clean into reset state -> restores W_online & W_ctx!
    dm_gov_reset_state();
    dm_gov_set_title_id(tid);
    assert(wait_norm_gt(5u));
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.82f, 5.4f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_scene_bucket() == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 15u);
    }

    puts("PASS: w61_bowser_phase8_runtime");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w61_gov_") as td:
            tmp = Path(td)
            cache_dir = tmp / "gov_cache"
            cache_dir.mkdir()
            env = dict(os.environ)
            env["TMPDIR"] = str(cache_dir)
            out, exe = _run_c(
                tmp,
                "t_w61_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
                env=env,
            )
            self.assertIn("PASS: w61_bowser_phase8_runtime", out)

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

    def test_hyper_gov_level6_cold_sleep_only_unload(self) -> None:
        code = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "nvn_ane.h"

int main(void) { @autoreleasepool {
    if (!nvn_ane_available()) {
        puts("PASS: w61_hgov_cold_trim (ANE unavailable)");
        return 0;
    }
    uint16_t in_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    for (int i = 0; i < NX_GOV_CHANNELS * NX_GOV_WINDOW; i++) {
        _Float16 h = (_Float16)0.4f;
        memcpy(&in_f16[i], &h, 2);
    }
    float y[NX_GOV_OUT_DIM] = {0};
    uint32_t seq = 0u;

    // Warm model while active (cold_sleep == 0).
    atomic_store(&dm_gov_ctrl_line_.cold_sleep, 0u);
    assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
    int warm = 0;
    for (int w = 0; w < 2000; w++) {
        if (nvn_hyper_gov_ane_poll(y, &seq) && seq >= 1u) { warm = 1; break; }
        usleep(1000);
    }
    assert(warm == 1);

    // level == 6 while NOT cold sleeping must NOT unload.
    nvn_hyper_gov_trim(6);
    assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
    uint32_t seq2 = 0u;
    int got2 = 0;
    for (int w = 0; w < 500; w++) {
        if (nvn_hyper_gov_ane_poll(y, &seq2) && seq2 > seq) { got2 = 1; break; }
        usleep(1000);
    }
    assert(got2 == 1);

    // level == 6 while cold_sleep == 1 unloads cleanly and can reload on demand.
    atomic_store(&dm_gov_ctrl_line_.cold_sleep, 1u);
    nvn_hyper_gov_trim(6);
    usleep(30000);
    atomic_store(&dm_gov_ctrl_line_.cold_sleep, 0u);
    assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
    uint32_t seq3 = 0u;
    int got3 = 0;
    for (int w = 0; w < 2000; w++) {
        if (nvn_hyper_gov_ane_poll(y, &seq3) && seq3 > seq2) { got3 = 1; break; }
        usleep(1000);
    }
    assert(got3 == 1);
    nvn_hyper_gov_trim(3);
    usleep(30000);
    puts("PASS: w61_hgov_cold_trim");
    return 0;
}}
'''
        with tempfile.TemporaryDirectory(prefix="w61_hgov_trim_") as td:
            tdir = Path(td)
            src = tdir / "hgov_cold_trim.m"
            exe = tdir / "hgov_cold_trim"
            src.write_text(code, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{HOST_DIR}", f"-I{NVN_DIR}",
                    str(src), str(NVN_HYPER_GOV_M), str(NVN_ANE_M),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 0, f"failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("PASS: w61_hgov_cold_trim", run.stdout)


if __name__ == "__main__":
    unittest.main()
