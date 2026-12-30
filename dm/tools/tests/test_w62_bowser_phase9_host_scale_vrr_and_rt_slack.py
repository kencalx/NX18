"""Wave 62 Track 2 (W62-2): Bowser Phase 9 — Non-DRS Dynamic Host Scale (1.50x <-> 1.25x <-> 1.00x),
Cool-Device VRR Self-Lock & fstep Collision Fixes, Spatial Audio RT-Load Underrun Gating,
and dm-encode Opportunistic RT Slack Borrowing verification suite.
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

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HLE_AUDIO_C = HOST_DIR / "hle_audio.c"
NVN_RT_H = NVN_DIR / "nvn_rt.h"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_MTL_H = NVN_DIR / "nvn_mtl.h"
THIS_TEST = Path(__file__).resolve()
ENV_SWITCHES_PY = REPO / "dm" / "tools" / "env_switches.py"
LINE128_PY = HOST_DIR / "tests" / "line128.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_AUDIO_C,
    NVN_RT_H,
    HLE_NVN_C,
    NVN_MTL_H,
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
        f"-I{NVN_DIR}",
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


class TestW62BowserPhase9Static(unittest.TestCase):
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
        for p in (DM_GOV_H, HLE_GOV_C, NVN_RT_H, NVN_MTL_H):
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
            self.assertEqual(new_dm, set(), f"new DM_* literal(s) added: {new_dm}")
            self.assertEqual(del_dm, set(), f"DM_* literal(s) removed: {del_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w62", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_dm_gov_h_phase9_abi_and_packing(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        self.assertNotIn("1u << 5", gov_h)
        for sym in (
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "#define NX_GOV_HOST_SCALE_API       1",
            "#define NX_GOV_AHC_HOST_SCALE_SHIFT 24u",
            "#define NX_GOV_AHC_HOST_SCALE_MASK  (0x3u << NX_GOV_AHC_HOST_SCALE_SHIFT)",
            "#define NX_GOV_HOST_SCALE_ELIG_BIT  (1u << 20)",
            "#define NX_GOV_HOST_SCALE_TRANS_BIT (1u << 21)",
            "#define NX_GOV_HOST_SCALE_CUR_SHIFT 22u",
            "#define NX_GOV_HOST_SCALE_CUR_MASK  (0x3u << NX_GOV_HOST_SCALE_CUR_SHIFT)",
            "static inline void dm_gov_note_host_scale_state(int eligible, uint32_t cur_step, int transitioned)",
            "static inline int dm_gov_host_scale_eligible(void)",
            "static inline uint32_t dm_gov_host_scale_cur_step(void)",
            "static inline int dm_gov_take_host_scale_transition(void)",
            "static inline uint32_t dm_gov_host_scale_step(void)",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        ah_fn = _extract_fn(gov_h, "static inline uint32_t dm_gov_autohdr_cadence(void)")
        self.assertIn("& NX_GOV_AHC_DIV_MASK", ah_fn)

        sa_fn = _extract_fn(gov_h, "static inline int dm_gov_spatial_audio_tier(int th, int low_power, int underrun_active)")
        self.assertIn("if (th >= 2 || low_power > 0 || underrun_active > 0) return NX_GOV_SPATIAL_BYPASS_2C;", sa_fn)
        self.assertIn("dm_gov_audio_rt_load_q8() >= 185u", sa_fn)

    def test_hle_audio_rt_load_underrun_gating(self) -> None:
        audio_c = HLE_AUDIO_C.read_text(encoding="utf-8")
        chk_fn = _extract_fn(audio_c, "static inline int audio_under_recent_check(aout *a, uint64_t ct)")
        self.assertIn("a->rt_load_ema_pm >= 550u", chk_fn)
        pull_fn = _extract_fn(audio_c, "static void pull_device(aout *a, uint8_t *dst, uint64_t bytes)")
        self.assertIn("audio_under_recent_check(", pull_fn)
        au_fn = _extract_fn(
            audio_c,
            "static OSStatus au_render(void *ctx, AudioUnitRenderActionFlags *f, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *bl)",
        )
        self.assertIn("audio_under_recent_check(", au_fn)

    def test_nvn_rt_h_slack_borrowing_and_contracts(self) -> None:
        rt_h = NVN_RT_H.read_text(encoding="utf-8")
        self.assertIn("#define NVN_RTW_ENCODE_CAP 0.30", rt_h)
        clamp_fn = _extract_fn(rt_h, "static inline double nvn_rt_budget_clamp_ms(")
        self.assertIn("double eff_enc_cap = enc_cap;", clamp_fn)
        self.assertIn("act0 > 0.0 && act1 > 0.0 && other + enc_cap < budget_ms", clamp_fn)
        self.assertIn("eff_enc_cap = enc_cap + 0.75 * slack;", clamp_fn)
        self.assertIn("double enc_res = act2 > 0.0 ? (act2 < enc_cap ? act2 : enc_cap) : 0.0;", clamp_fn)

    def test_nvn_mtl_h_and_hle_nvn_c_contracts(self) -> None:
        mtl_h = NVN_MTL_H.read_text(encoding="utf-8")
        for sym in (
            "float mtl_native_scale_ceiling(void);",
            "float mtl_native_scale_now(void);",
            "int mtl_set_native_scale_target(float target_scale);",
        ):
            self.assertIn(sym, mtl_h, f"missing {sym} in nvn_mtl.h")

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        vrr_fn = _extract_fn(nvn_c, "static int gov_vrr_cadence_allowed(void)")
        self.assertIn("if (!display_mode() && (dm_fps_state ? (nvn_fstep_target(dm_fps_state) > 0) : fps_high())) return 0;", vrr_fn)
        self.assertIn("nvn_render_scale_now(NULL) > 0.62", vrr_fn)
        self.assertIn("mtl_native_scale_ceiling() > 1.05f && mtl_native_scale_now() > 1.02f", vrr_fn)

        fps_fn = _extract_fn(nvn_c, "int nvn_game_fps(void)")
        self.assertIn("gov_vrr_cadence_allowed()", fps_fn)
        self.assertIn("dm_gov_cadence_target_hz()", fps_fn)

        pub_fn = _extract_fn(nvn_c, "static void gov_sample_publish(")
        for sym in (
            "mtl_native_scale_ceiling()",
            "mtl_native_scale_now()",
            "dm_gov_note_host_scale_state(",
            "dm_gov_host_scale_step()",
            "mtl_set_native_scale_target(",
            "cur_s / ceil_s",
        ):
            self.assertIn(sym, pub_fn, f"missing {sym} in gov_sample_publish")

    def test_hle_gov_c_phase9_contracts(self) -> None:
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "uint8_t  host_scale_step;",
            "uint8_t  host_scale_down_streak;",
            "uint8_t  host_scale_up_streak;",
            "uint8_t  host_scale_exog_ticks;",
            "uint64_t last_host_scale_ns;",
            "dm_gov_host_scale_eligible()",
            "dm_gov_take_host_scale_transition()",
            "g_gov.host_scale_exog_ticks > 0u",
            "NX_GOV_AHC_HOST_SCALE_SHIFT",
            "float eff_target_fps =",
            "int vrr_40 = (th >= 2) || ((th >= 1 || lp) && therm_pressure >= 0.88f);",
            "int vrr_48 = !vrr_40 && ((th >= 1 && therm_pressure >= 0.72f) || lp);",
            "gpu_dvfs_eff < 1.45f || gpu_busy < 0.68f",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")


@unittest.skipUnless(IS_DARWIN, "native Darwin C11 runtime harness runs on macOS")
class TestW62BowserPhase9Runtime(unittest.TestCase):
    def test_phase9_host_scale_vrr_ane_recovery_audio_and_rt_slack(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dm_gov.h"
#include "nvn_rt.h"

// Mock ANE hooks to exercise pretick poll_nowait miss recovery paths.
static _Atomic int g_nowait_ok = 1;
static _Atomic int g_poll_ok = 1;
static _Atomic int g_poll_fail_once = 0;
static _Atomic int g_submit_ok = 1;
static _Atomic int g_cpu_ok = 1;
static _Atomic int g_ane_submits = 0;
static _Atomic int g_nowait_calls = 0;
static _Atomic int g_poll_calls = 0;
static _Atomic int g_cpu_calls = 0;
static _Atomic uint32_t g_ane_seq = 0u;
static _Atomic int g_ane_enabled = 0;

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    if (!atomic_load(&g_ane_enabled)) return 0;
    atomic_fetch_add(&g_ane_submits, 1);
    if (!atomic_load(&g_submit_ok)) return 0;
    atomic_fetch_add(&g_ane_seq, 1u);
    return 1;
}

static void fill_y12(float out_y12[NX_GOV_OUT_DIM]) {
    for (int j = 0; j < NX_GOV_LATENT; j++) out_y12[j] = 0.2f;
    out_y12[8] = -0.10f;
    out_y12[9] = 0.05f;
    out_y12[10] = 0.10f;
    out_y12[11] = 0.20f;
}

int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!atomic_load(&g_ane_enabled)) return 0;
    atomic_fetch_add(&g_nowait_calls, 1);
    if (!atomic_load(&g_nowait_ok)) return 0;
    fill_y12(out_y12);
    *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!atomic_load(&g_ane_enabled)) return 0;
    atomic_fetch_add(&g_poll_calls, 1);
    if (atomic_load(&g_poll_fail_once) > 0) {
        atomic_fetch_sub(&g_poll_fail_once, 1);
        return 0;
    }
    if (!atomic_load(&g_poll_ok)) return 0;
    fill_y12(out_y12);
    *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                               float out_y12[NX_GOV_OUT_DIM]) {
    (void)in_bc1s_f16;
    if (!atomic_load(&g_ane_enabled)) return 0;
    atomic_fetch_add(&g_cpu_calls, 1);
    if (!atomic_load(&g_cpu_ok)) return 0;
    fill_y12(out_y12);
    return 1;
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

// Mirror of hle_nvn.c gov_vrr_cadence_allowed() for exhaustive truth-table verification.
static int sim_vrr_cadence_allowed(int display_mode, int fstep, int drs, double drs_scale, float ceil_s, float cur_s) {
    if (!display_mode && fstep) return 0;
    if (drs && drs_scale > 0.62) return 0;
    if (!drs && ceil_s > 1.05f && cur_s > 1.02f) return 0;
    return 1;
}

// Mirror of hle_audio.c RT-load-gated under_recent check.
static int sim_audio_under_recent(uint64_t ul, uint64_t ct, uint32_t rt_load_ema_pm) {
    return (ul && ct >= ul && ct - ul < 2000000000ull && rt_load_ema_pm >= 550u) ? 1 : 0;
}

int main(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "ctrl line must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "telem line must be 128 B");
#ifndef NX_GOV_HOST_SCALE_API
#error "NX_GOV_HOST_SCALE_API must be defined"
#endif

    uint64_t t = 1000000000ull;

    // -----------------------------------------------------------------------
    // 1. 128 B ABI & Atomic Bit-Packing (bits 24..25 in ah_cadence; bits 20..23 in os_mp_hold)
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    assert(dm_gov_host_scale_step() == 0u);
    assert(dm_gov_host_scale_eligible() == 0);
    assert(dm_gov_host_scale_cur_step() == 0u);
    assert(dm_gov_take_host_scale_transition() == 0);

    // Pack all ah_cadence fields together and confirm strict bit isolation.
    atomic_store(&dm_gov_ctrl_line_.evals, 1u);
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    uint32_t packed_ahc = 2u | NX_GOV_AHC_QUALITY_BOOST | NX_GOV_AHC_PCORE_FLOOR |
                          NX_GOV_AHC_STEADY_1HZ | (48u << NX_GOV_AHC_CADENCE_SHIFT) |
                          (2u << NX_GOV_AHC_HOST_SCALE_SHIFT);
    atomic_store(&dm_gov_ctrl_line_.ah_cadence, packed_ahc);
    assert(dm_gov_autohdr_cadence() == 2u);
    assert(dm_gov_quality_boost() == 1);
    assert(dm_gov_pcore_floor() == 1);
    assert(dm_gov_steady_1hz() == 1);
    assert(dm_gov_cadence_target_hz() == 48u);
    assert(dm_gov_host_scale_step() == 2u);
    // Inactive returns 0u even if bits 24..25 are non-zero.
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    assert(dm_gov_host_scale_step() == 0u);

    // Atomic CAS packing in os_mp_hold preserves bit 0 (OS MP hold) and bits 8..19 (audio RT telemetry).
    dm_gov_reset_state();
    dm_gov_note_os_memory_pressure(1);
    dm_gov_note_audio_rt_telemetry(177u, 1u, 1);
    dm_gov_note_host_scale_state(1, 2u, 1);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 1u);
    assert(dm_gov_audio_rt_load_q8() == 177u);
    assert(dm_gov_audio_rt_spatial_tier() == 1u);
    assert(dm_gov_audio_rt_surr_active() == 1);
    assert(dm_gov_host_scale_eligible() == 1);
    assert(dm_gov_host_scale_cur_step() == 2u);
    // Clearing OS MP bit 0 and updating audio RT preserves bits 20..23.
    dm_gov_note_os_memory_pressure(0);
    dm_gov_note_audio_rt_telemetry(90u, 0u, 1);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 0u);
    assert(dm_gov_audio_rt_load_q8() == 90u);
    assert(dm_gov_host_scale_eligible() == 1);
    assert(dm_gov_host_scale_cur_step() == 2u);
    // Calling note_host_scale_state(transitioned=0) keeps latched TRANS_BIT until taken.
    dm_gov_note_host_scale_state(1, 1u, 0);
    assert(dm_gov_host_scale_cur_step() == 1u);
    assert(dm_gov_take_host_scale_transition() == 1);
    assert(dm_gov_take_host_scale_transition() == 0);
    assert(dm_gov_host_scale_eligible() == 1);
    assert(dm_gov_host_scale_cur_step() == 1u);
    assert(dm_gov_audio_rt_load_q8() == 90u);

    // Host scale bits must NOT trip os_mp_hold in dm_gov_shield_defer_sweeps.
    dm_gov_note_pso_compile(2u);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 3.6f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_shield_defer_sweeps() == 1);
    }
    dm_gov_note_pso_inflight(0u);

    // -----------------------------------------------------------------------
    // 2. Non-DRS Dynamic Host Scale (1.50x -> 1.25x -> 1.00x -> 1.25x -> 1.50x)
    //    + 5s/8s dwell + hysteresis + RLS exogenous isolation + VRR blocked until step 2
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    dm_gov_note_host_scale_state(1, 0u, 0);
    // Warm up RLS online weights first in steady state.
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.72f, 4.2f);
        s.present_margin_ms = 1.5f;
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm_warm = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_warm > 5u);
    assert(dm_gov_host_scale_step() == 0u);
    assert(dm_gov_cadence_target_hz() == 0u);

    // Sustained th=1 + high gpu_busy + high dvfs_ratio: 3 ticks stay at step 0, 4th steps 0 -> 1; VRR stays blocked!
    for (int k = 1; k <= 4; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.86f, 5.2f);
        s.thermal_level = 1u;
        s.gpu_dvfs_ratio = 2.35f;
        s.present_margin_ms = 0.5f;
        dm_gov_tick_250ms(&s);
        if (k < 4) assert(dm_gov_host_scale_step() == 0u);
        else assert(dm_gov_host_scale_step() == 1u);
        assert(dm_gov_cadence_target_hz() == 0u);
    }
    uint32_t norm_at_step1 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    uint32_t rb_at_step1 = atomic_load(&dm_gov_ctrl_line_.rollbacks);

    // Next 2 ticks after step change are exogenously isolated -> rt_over + negative margin must NOT rollback RLS!
    for (int k = 0; k < 2; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.86f, 5.2f);
        s.thermal_level = 1u;
        s.gpu_dvfs_ratio = 2.35f;
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_at_step1);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_at_step1);
        assert(dm_gov_host_scale_step() == 1u);
        assert(dm_gov_cadence_target_hz() == 0u);
    }

    // Enforce 5.0 s dwell (20 ticks since step 0->1; we ran 2 ticks, so next 17 ticks must hold step 1 and VRR=0).
    for (int k = 0; k < 17; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.86f, 5.2f);
        s.thermal_level = 1u;
        s.gpu_dvfs_ratio = 2.35f;
        s.present_margin_ms = 0.5f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 1u);
        assert(dm_gov_cadence_target_hz() == 0u);
    }
    // Tick 20 after step 0->1 (5.0 s elapsed): steps 1 -> 2 (1.00x).
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.86f, 5.2f);
        s.thermal_level = 1u;
        s.gpu_dvfs_ratio = 2.35f;
        s.present_margin_ms = 0.5f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 2u);
    }

    // Now at step 2 (1.00x), VRR is unblocked and engages 40 Hz after 4 sustained ticks!
    for (int k = 0; k < 4; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 5.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        s.present_margin_ms = 0.5f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);

    // Cool down: first drain q_excess_j / precool_active and verify VRR unlatches AND step recovers 2 -> 1 -> 0 with 8 s dwell!
    int saw_vrr_clear = 0;
    int saw_step1 = 0;
    int saw_step0 = 0;
    int step2_ticks = 0;
    for (int k = 0; k < 200; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.48f, 2.8f);
        s.thermal_level = 0u;
        s.gpu_dvfs_ratio = 1.0f;
        s.fps = (dm_gov_cadence_target_hz() == 40u) ? 40.0f : 60.0f;
        s.present_margin_ms = 3.2f;
        s.avail_mb = 3000u;
        dm_gov_tick_250ms(&s);
        if (dm_gov_cadence_target_hz() == 0u) saw_vrr_clear = 1;
        uint32_t st = dm_gov_host_scale_step();
        if (st == 2u) {
            step2_ticks++;
            // Must NOT cold-sleep while holding step > 0!
            assert(dm_gov_is_cold_sleeping() == 0);
        } else if (st == 1u) {
            saw_step1 = 1;
            assert(dm_gov_is_cold_sleeping() == 0);
        } else if (st == 0u && saw_step1) {
            saw_step0 = 1;
            break;
        }
    }
    assert(saw_vrr_clear == 1);
    assert(step2_ticks >= 16); // At least 16 clean ticks before 2 -> 1
    assert(saw_step1 == 1);
    assert(saw_step0 == 1);

    // Urgent step-down (th >= 2 or avail_mb < 1850) requires only 2 ticks.
    dm_gov_reset_state();
    dm_gov_note_host_scale_state(1, 0u, 0);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.70f, 3.8f);
        s.avail_mb = 1800u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 0u);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 1u);
    }

    // -----------------------------------------------------------------------
    // 3. Cool-Device VRR False Trigger Fix (gpu_busy=0.35, gpu_dvfs_ratio=2.35)
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    for (int k = 0; k < 20; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.35f, 3.8f);
        s.gpu_dvfs_ratio = 2.35f; // Low idle GPU clock while cool & light!
        s.present_margin_ms = 2.5f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }

    // -----------------------------------------------------------------------
    // 4. 40 Hz Active Effective-Target-FPS Alignment (0 false rollbacks, 0 false hitch)
    //    + Clean Recovery when th == 0 && therm_pressure < 0.45 && gpu_busy < 0.68
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    for (int k = 0; k < 14; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.75f, 4.1f);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 5u);
    // Latch 40 Hz via genuine thermal pressure (th=2, gpu_busy=0.90, dvfs=2.35).
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 4.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);
    uint32_t rb_before_40 = atomic_load(&dm_gov_ctrl_line_.rollbacks);

    // Run 8 ticks at 40 fps (target_fps=60) with low gpu_busy=0.55 and idle low clock dvfs=2.0:
    // 27 ms present gap is 1.08x of 25 ms (40 Hz) -> NOT a hitch; 40/40 fps -> 0 false rollbacks;
    // unlatches cleanly to 0u (60 Hz) on tick 8!
    for (int k = 1; k <= 8; k++) {
        dm_gov_note_present_gap_100us(270u);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.55f, 3.8f);
        s.fps = 40.0f;
        s.target_fps = 60.0f;
        s.gpu_dvfs_ratio = 2.0f;
        s.present_margin_ms = 2.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before_40);
        assert(dm_gov_shield_flags() == 0u);
        if (k < 8) assert(dm_gov_cadence_target_hz() == 40u);
        else assert(dm_gov_cadence_target_hz() == 0u);
    }

    // -----------------------------------------------------------------------
    // 5. ANE Pre-Tick poll_nowait Miss Recovery
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    atomic_store(&g_ane_enabled, 1);
    atomic_store(&g_ane_submits, 0);
    atomic_store(&g_nowait_calls, 0);
    atomic_store(&g_poll_calls, 0);
    atomic_store(&g_cpu_calls, 0);
    atomic_store(&g_ane_seq, 0u);

    // Case A: pretick submits and poll_nowait hits -> 0 extra submit, 0 blocking poll, ane_evals==1, cpu_evals==0.
    atomic_store(&g_nowait_ok, 1);
    atomic_store(&g_poll_ok, 1);
    atomic_store(&g_poll_fail_once, 0);
    atomic_store(&g_submit_ok, 1);
    atomic_store(&g_cpu_ok, 1);
    {
        dm_gov_sample_t sp = mk_sample(t += 218000000ull, 0.72f, 4.0f);
        dm_gov_pretick_250ms(&sp);
        int sub_after_pre = atomic_load(&g_ane_submits);
        assert(sub_after_pre == 1);
        dm_gov_sample_t st = mk_sample(t += 32000000ull, 0.72f, 4.0f);
        dm_gov_tick_250ms(&st);
        assert(atomic_load(&g_nowait_calls) == 1);
        assert(atomic_load(&g_poll_calls) == 0);
        assert(atomic_load(&g_ane_submits) == sub_after_pre);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.cpu_evals) == 0u);
    }

    // Case B: pretick submits, poll_nowait misses -> zero-stall fallback to cpu_eval_f16 (0 blocking poll, 0 extra submit).
    atomic_store(&g_nowait_ok, 0);
    atomic_store(&g_poll_ok, 1);
    atomic_store(&g_cpu_ok, 1);
    {
        int sub0 = atomic_load(&g_ane_submits);
        dm_gov_sample_t sp = mk_sample(t += 218000000ull, 0.74f, 4.1f);
        dm_gov_pretick_250ms(&sp);
        assert(atomic_load(&g_ane_submits) == sub0 + 1);
        dm_gov_sample_t st = mk_sample(t += 32000000ull, 0.74f, 4.1f);
        dm_gov_tick_250ms(&st);
        assert(atomic_load(&g_poll_calls) == 0);
        assert(atomic_load(&g_ane_submits) == sub0 + 1);
        assert(atomic_load(&g_cpu_calls) == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.cpu_evals) == 1u);
    }
    atomic_store(&g_ane_enabled, 0);

    // -----------------------------------------------------------------------
    // 6. Spatial Audio Transient Game-Thread Underrun RT-Load Gating
    // -----------------------------------------------------------------------
    dm_gov_reset_state();
    {
        uint64_t ul = 5000000000ull;
        uint64_t ct = 5500000000ull; // 0.5 s after guest-thread underrun
        // Low CoreAudio RT load (20% = 200 pm < 550 pm) -> NOT an RT overload -> Spatial FULL preserved!
        int u_low = sim_audio_under_recent(ul, ct, 200u);
        assert(u_low == 0);
        assert(dm_gov_spatial_audio_tier(0, 0, u_low) == NX_GOV_SPATIAL_FULL);
        // Boundary 549 pm -> still FULL; 550 pm -> BYPASS_2C!
        assert(sim_audio_under_recent(ul, ct, 549u) == 0);
        int u_hi = sim_audio_under_recent(ul, ct, 550u);
        assert(u_hi == 1);
        assert(dm_gov_spatial_audio_tier(0, 0, u_hi) == NX_GOV_SPATIAL_BYPASS_2C);
        // Stale underrun (>= 2 s) -> FULL even at high load.
        assert(sim_audio_under_recent(ul, ul + 2000000000ull, 700u) == 0);
    }

    // -----------------------------------------------------------------------
    // 7. dm-encode Opportunistic RT Slack Borrowing (nvn_rt_budget_clamp_ms)
    // -----------------------------------------------------------------------
    {
        const double P60 = 1000.0 / 60.0;
        const double B2P = P60 * 1.45; // 24.166667 ms

        // OOT scenario: main + replay = 9.31 ms -> slack = 9.8567 ms -> eff_enc_cap = 5.0 + 0.75 * 9.8567 = 12.3925 ms
        double oot_act[3] = {4.31, 5.00, 0.0};
        double e_oot = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.0, oot_act, 2, 145);
        assert(fabs(e_oot - 12.3925) < 0.01);
        assert(oot_act[0] + oot_act[1] + e_oot < B2P);

        // P5R scenario: main + replay = 16.33 ms -> slack = 2.8367 ms -> eff_enc_cap = 5.0 + 0.75 * 2.8367 = 7.1275 ms
        double p5r_act[3] = {7.00, 9.33, 0.0};
        double e_p5r = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 10.0, p5r_act, 2, 145);
        assert(fabs(e_p5r - 7.1275) < 0.01);
        assert(p5r_act[0] + p5r_act[1] + e_p5r < B2P);

        // Heavy main+replay: enc_cap stays strictly <= 5.00 ms and main/replay shares are preserved!
        double heavy[3] = {15.00, 15.00, 14.60};
        double hm = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_MAIN, P60, 15.00, heavy, 2, 145);
        heavy[0] = hm;
        double hr = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, P60, 15.00, heavy, 2, 145);
        heavy[1] = hr;
        double he = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 14.60, heavy, 2, 145);
        assert(fabs(he - 5.00) < 1e-4);
        assert(hm + hr + he <= B2P + 1e-5);

        // Startup guard: if either main or replay has not declared (0.0), do NOT borrow slack -> capped at 5.00 ms.
        double start_act[3] = {0.0, 5.00, 0.0};
        double e_start = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, P60, 12.0, start_act, 2, 145);
        assert(fabs(e_start - 5.00) < 1e-5);
        assert(!nvn_rt_enc_starved(P60, 5.00, 14.60));
    }

    // -----------------------------------------------------------------------
    // 8. gov_vrr_cadence_allowed() Guard Truth Table
    // -----------------------------------------------------------------------
    assert(sim_vrr_cadence_allowed(0, 1, 0, 1.0, 1.00f, 1.00f) == 0); // OOT: !display_mode && fstep_on -> blocked
    assert(sim_vrr_cadence_allowed(1, 0, 1, 0.85, 1.00f, 1.00f) == 0); // DRS > 0.62 -> blocked
    assert(sim_vrr_cadence_allowed(1, 0, 1, 0.60, 1.00f, 1.00f) == 1); // DRS <= 0.62 -> allowed
    assert(sim_vrr_cadence_allowed(1, 0, 0, 1.0, 1.50f, 1.25f) == 0); // Non-DRS 1.50x at 1.25x -> blocked
    assert(sim_vrr_cadence_allowed(1, 0, 0, 1.0, 1.50f, 1.00f) == 1); // Non-DRS 1.50x shed to 1.00x -> allowed
    assert(sim_vrr_cadence_allowed(1, 0, 0, 1.0, 1.00f, 1.00f) == 1); // Non-DRS 1.00x -> allowed

    puts("PASS: w62_bowser_phase9_runtime");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w62_gov_") as td:
            tmp = Path(td)
            out, exe = _run_c(
                tmp,
                "t_w62_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
            )
            self.assertIn("PASS: w62_bowser_phase9_runtime", out)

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


if __name__ == "__main__":
    unittest.main()
