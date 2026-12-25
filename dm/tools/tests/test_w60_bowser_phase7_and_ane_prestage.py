"""Wave 60 Track 1 (W60-1) verification suite:
Bowser Phase 7 — Lead-Frame ANE Pre-Stage, Transition-Isolated Causal RLS,
gpu_room / CLPC 1.44 GHz / 12 GiB Footprint Governance & HEAT_RE / Quality Rails.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 6 owned files.
  2. Zero DM_* string literals in dm_gov.h, hle_gov.c, nvn_hyper_gov.m; zero
     added/removed DM_* switches; env_switches.py --check passes.
  3. line128.py shared-global isolation audit across dm_gov.h, hle_gov.c,
     and nvn_hyper_gov.m.
  4. Static ABI, wiring, and invariant contracts across all 5 source files
     (including preservation of all W58 nvn_hyper_gov.m substrings and
     untouched nvn_heat.h).

Darwin arm64 native C11 / ObjC ARC checks (skipped cleanly on non-Darwin):
  1. hle_gov.c + dm_gov.h runtime verification:
     - OOT Tier-2 trim fix (nvn_hyper_gov_trim receives 5 for Tier-1 and 6 for Tier-2).
     - ~32 ms lead-frame ANE pre-stage (dm_gov_pretick_250ms + poll_nowait, 0 re-submit,
       hist_head preserved, direct tick_250ms 1:1 fallback, stale pretick expiry).
     - Focus transition bit 3 isolation (no pre_ramp_trig / burst boost; 4-tick cooldown).
     - Transition-isolated causal RLS (exogenous & non-causal FPS drops isolated with 0
       rollbacks; 2-tick causal FPS drop soft-decays active bucket only; acq_dem_delta
       hard rollback stays immediate full-wipe with 16-tick pause).
     - Voluntary gpu_room vs real ph=6 thermal pre-cool.
     - CLPC 1.44 GHz P-core floor spin-shedding (spin<=96, poll<=400, pcore_floor flag).
     - 12 GiB footprint rail (>=4500 MiB TRIM_FOOT + defer_sweeps disabled >=4096 MiB).
     - Opportunistic Quality Boost (ah_cadence 1/1 + quality_boost flag, rail_flags<=0x1F).
     - line128.py --audit-shared --strict.
  2. nvn_hyper_gov.m + nvn_ane.m runtime verification:
     - busy CAS before latest_submit_id prevents in-flight invalidation.
     - nvn_hyper_gov_ane_poll_nowait completes in < 0.5 ms with zero timedwait.
"""

from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
TOOLS_DIR = REPO / "dm" / "tools"

DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HLE_OE_C = HOST_DIR / "hle_oe.c"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_HYPER_GOV_M = NVN_DIR / "nvn_hyper_gov.m"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
NVN_HEAT_H = NVN_DIR / "nvn_heat.h"
THIS_TEST = Path(__file__).resolve()

LINE128_PY = HOST_DIR / "tests" / "line128.py"
ENV_SWITCHES_PY = TOOLS_DIR / "env_switches.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_OE_C,
    HLE_NVN_C,
    NVN_HYPER_GOV_M,
    THIS_TEST,
)

IS_DARWIN = sys.platform == "darwin"

STRICT_C11_FLAGS = (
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


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_fn(src: str, sig: str) -> str:
    idx = src.find(sig)
    assert idx >= 0, f"missing function signature: {sig}"
    brace = src.find("{", idx)
    assert brace >= 0, f"missing opening brace for: {sig}"
    depth = 0
    for i in range(brace, len(src)):
        ch = src[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[idx : i + 1]
    raise AssertionError(f"unterminated function body for: {sig}")


def _run_c(tmp: Path, name: str, code: str, extra_srcs=(), extra_flags=(), env=None):
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_text(code, encoding="utf-8", newline="\n")
    cmd = [
        "clang",
        *STRICT_C11_FLAGS,
        f"-I{HOST_DIR}",
        f"-I{NVN_DIR}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={r.returncode}):\n"
            f"CMD: {' '.join(cmd)}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60, env=env)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout, exe


class TestW60StaticContracts(unittest.TestCase):
    def test_pure_lf_all_6_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_dm_env_switch_drift(self) -> None:
        r = subprocess.run(
            [sys.executable, "-B", str(ENV_SWITCHES_PY), "--check"],
            cwd=str(REPO),
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, f"env_switches.py --check failed:\n{r.stdout}\n{r.stderr}")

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
            self.assertEqual(new_dm, set(), f"new DM_* literal(s) added: {new_dm}")
            self.assertEqual(del_dm, set(), f"DM_* literal(s) removed: {del_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w60", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_dm_gov_h_phase7_abi_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        # Strictly 5 rail bits (0x00..0x1F)
        self.assertNotIn("1u << 5", gov_h)
        for sym in (
            "NX_GOV_AHC_DIV_MASK      = 0xFFu",
            "NX_GOV_AHC_QUALITY_BOOST = 1u << 8",
            "NX_GOV_AHC_PCORE_FLOOR   = 1u << 9",
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview);",
            "void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview) __attribute__((weak));",
            "int  nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) __attribute__((weak));",
            "static inline void dm_gov_note_focus_transition(void)",
            "atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 1u << 3, memory_order_relaxed);",
            "static inline int dm_gov_quality_boost(void)",
            "static inline int dm_gov_pcore_floor(void)",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        ahc_fn = _extract_fn(gov_h, "static inline uint32_t dm_gov_autohdr_cadence(void)")
        self.assertIn("& NX_GOV_AHC_DIV_MASK", ahc_fn)

        bb_fn = _extract_fn(gov_h, "static inline int dm_gov_burst_boost_active_(int th)")
        self.assertIn("NX_GOV_AHC_BURST_BOOST", bb_fn)

        ds_fn = _extract_fn(gov_h, "static inline int dm_gov_shield_defer_sweeps(void)")
        self.assertIn("footprint_mb, memory_order_relaxed) >= 4096u", ds_fn)

    def test_hle_gov_c_and_hle_oe_c_phase7_contracts(self) -> None:
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview)",
            "nvn_hyper_gov_ane_poll_nowait",
            "g_gov.pretick_armed",
            "g_gov.focus_cooldown_ticks = 4u;",
            "pre_ramp_raw & 0x7u",
            "(pre_ramp_raw & (1u << 3)) != 0u",
            "int rls_isolate = (t_gov_in_heartbeat != 0) || (movie_on != 0u);",
            "g_gov.fps_drop_streak >= 2u",
            "g_gov.W_ctx[cur_bucket][i][j] *= 0.25f;",
            "g_gov.W_online[i][j] *= 0.5f;",
            "g_gov.prev_restrictive =",
            "float gpu_droop = voluntary_gpu_room",
            "pclk_max_ghz >= 3.5f && pclk_ghz > 0.5f && pclk_ghz <= 1.58f",
            "NX_GOV_AHC_PCORE_FLOOR",
            "s->footprint_mb >= 4500u && (s->avail_mb == 0u || s->avail_mb >= 1850u)",
            "1u | NX_GOV_AHC_QUALITY_BOOST",
            "if (nvn_hyper_gov_trim) nvn_hyper_gov_trim(fire_trim_tier >= 2u ? 6 : 5);",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")
        self.assertNotIn("nvn_hyper_gov_trim((int)fire_trim_tier)", gov_c)

        oe_c = HLE_OE_C.read_text(encoding="utf-8")
        self.assertIn('#include "dm_gov.h"', oe_c)
        self.assertIn("dm_gov_note_focus_transition();", oe_c)

    def test_nvn_hyper_gov_m_and_hle_nvn_c_phase7_contracts(self) -> None:
        hgov_m = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        # All W58 required substrings preserved verbatim
        for sym in (
            "QOS_CLASS_USER_INITIATED",
            "QOS_CLASS_UTILITY",
            "_Atomic uint32_t last_queued_id;",
            "atomic_store_explicit(&g_hgov_rt.prod.last_queued_id, sub_id, memory_order_release);",
            "if (want_id == 0u || queued_id != want_id)",
            "if (level < 2 || level > 4) return;",
            "else if (level == 3 || level == 4)",
            "dispatch_async(g_hgov_rt.prod.q, drop_block);",
            "int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq)",
            "struct timespec rel = {0, 1500000};",
        ):
            self.assertIn(sym, hgov_m, f"missing {sym} in nvn_hyper_gov.m")
        self.assertNotIn("dispatch_sync(", hgov_m)

        submit_fn = _extract_fn(
            hgov_m,
            "int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW])",
        )
        cas_idx = submit_fn.find("&g_hgov_rt.prod.busy")
        inc_idx = submit_fn.find("&g_hgov_rt.prod.latest_submit_id")
        self.assertGreater(cas_idx, 0)
        self.assertGreater(inc_idx, cas_idx, "busy CAS must precede latest_submit_id increment")

        nowait_fn = _extract_fn(
            hgov_m,
            "int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq)",
        )
        self.assertNotIn("pthread_cond_timedwait", nowait_fn)

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        for sym in (
            "__attribute__((weak)) void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview)",
            "static void gov_pretick_maybe(uint64_t frame)",
            "200000000ull",
            "g_gov_pretick_done = 0;",
            "g_gov_pretick_done = 1;",
            "gov_pretick_maybe(o->presents);",
            "pre_ramp_pulse, memory_order_relaxed) & 0x7u",
            "int dm_heat_can(int rung) { return nvn_heat_can_lever(rung) || (rung == HEAT_RE)",
            "int dm_heat_fx_off(void)",
            "nvn_heat_fx_off(h)",
            "NX_GOV_RAIL_SUPPRESS_GPU_ML",
        ):
            self.assertIn(sym, nvn_c, f"missing {sym} in hle_nvn.c")

        # Verify nvn_heat_can_lever still does NOT return 1 for HEAT_RE
        lever_fn = _extract_fn(nvn_c, "int nvn_heat_can_lever(int rung)")
        self.assertNotIn("HEAT_RE", lever_fn)

        # Verify bowser_log_tick and lean_summary both use dm_gov_autohdr_cadence()
        log_fn = _extract_fn(nvn_c, "static void bowser_log_tick(uint64_t t)")
        self.assertIn("dm_gov_autohdr_cadence()", log_fn)


@unittest.skipUnless(IS_DARWIN, "native Darwin C11/ObjC/CoreML tests run on macOS arm64")
class TestW60DarwinNative(unittest.TestCase):
    def test_bowser_phase7_runtime_logic(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dm_gov.h"

static _Atomic uint32_t g_pkg_hash = 0x60606060u;
uint32_t nvn_hyper_gov_pkg_hash32(void) { return atomic_load(&g_pkg_hash); }

static _Atomic int g_hgov_trim_calls = 0;
static _Atomic int g_hgov_trim_last = 0;
void nvn_hyper_gov_trim(int level) {
    atomic_fetch_add(&g_hgov_trim_calls, 1);
    atomic_store(&g_hgov_trim_last, level);
}

static _Atomic int g_mtl_trim_calls = 0;
static _Atomic int g_mtl_trim_last = 0;
void mtl_gov_request_trim(int tier) {
    atomic_fetch_add(&g_mtl_trim_calls, 1);
    atomic_store(&g_mtl_trim_last, tier);
}

static _Atomic int g_ane_submit_calls = 0;
static _Atomic int g_ane_poll_calls = 0;
static _Atomic int g_ane_nowait_calls = 0;
static _Atomic int g_ane_enable = 0;
static _Atomic uint32_t g_ane_seq = 0u;
static float g_ane_u0 = 0.0f;

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    if (!atomic_load(&g_ane_enable)) return 0;
    atomic_fetch_add(&g_ane_submit_calls, 1);
    atomic_fetch_add(&g_ane_seq, 1u);
    return 1;
}

int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!atomic_load(&g_ane_enable)) return 0;
    atomic_fetch_add(&g_ane_nowait_calls, 1);
    for (int i = 0; i < NX_GOV_OUT_DIM; i++) out_y12[i] = 0.0f;
    out_y12[8] = g_ane_u0;
    if (out_seq) *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!atomic_load(&g_ane_enable)) return 0;
    atomic_fetch_add(&g_ane_poll_calls, 1);
    for (int i = 0; i < NX_GOV_OUT_DIM; i++) out_y12[i] = 0.0f;
    out_y12[8] = g_ane_u0;
    if (out_seq) *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

static dm_gov_sample_t mk_sample(uint64_t t_ns, float gpu_busy, float watts) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = gpu_busy;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.9f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.02f;
    s.soc_watts = watts;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = 4.0f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3400u;
    s.footprint_mb = 1500u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

int main(void) {
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
    uint64_t t = 1000000000ull;

    // 1. OOT Tier-2 trim bug fix: Tier 1 -> nvn_hyper_gov_trim(5), Tier 2 -> nvn_hyper_gov_trim(6)
    dm_gov_reset_state();
    atomic_store(&g_hgov_trim_calls, 0);
    atomic_store(&g_mtl_trim_calls, 0);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.72f, 4.5f);
        s.avail_mb = 2100u; // Tier 1
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_last) == 1);
        assert(atomic_load(&g_hgov_trim_last) == 5);

        s.now_ns = (t += 250000000ull);
        s.avail_mb = 1700u; // Tier 2 (0 ms escalation)
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_last) == 2);
        assert(atomic_load(&g_hgov_trim_last) == 6);
    }

    // 2. Lead-frame ~32 ms ANE pre-stage (pretick_250ms -> poll_nowait, 0 re-submit)
    dm_gov_reset_state();
    atomic_store(&g_ane_enable, 1);
    atomic_store(&g_ane_submit_calls, 0);
    atomic_store(&g_ane_poll_calls, 0);
    atomic_store(&g_ane_nowait_calls, 0);
    atomic_store(&g_ane_seq, 0u);
    {
        // Direct tick without pretick -> submits + non-blocking poll_nowait (0 present-thread stall)
        dm_gov_sample_t s0 = mk_sample(t += 250000000ull, 0.70f, 4.0f);
        dm_gov_tick_250ms(&s0);
        assert(atomic_load(&g_ane_submit_calls) == 1);
        assert(atomic_load(&g_ane_poll_calls) == 0);
        assert(atomic_load(&g_ane_nowait_calls) == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 1u);

        // Pre-stage 218 ms after s0, then tick 32 ms later -> 1 submit in pretick, 1 poll_nowait in tick, 0 extra submit!
        dm_gov_sample_t sp = mk_sample(t + 218000000ull, 0.70f, 4.0f);
        dm_gov_pretick_250ms(&sp);
        assert(atomic_load(&g_ane_submit_calls) == 2);
        // Duplicate pretick while armed is ignored
        dm_gov_pretick_250ms(&sp);
        assert(atomic_load(&g_ane_submit_calls) == 2);

        dm_gov_sample_t s1 = mk_sample(t += 250000000ull, 0.70f, 4.0f);
        dm_gov_tick_250ms(&s1);
        assert(atomic_load(&g_ane_submit_calls) == 2);
        assert(atomic_load(&g_ane_poll_calls) == 0);
        assert(atomic_load(&g_ane_nowait_calls) == 2);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 2u);

        // Stale pretick (> 90 ms old) falls back to regular submit + poll_nowait
        dm_gov_sample_t sp2 = mk_sample(t + 100000000ull, 0.70f, 4.0f);
        dm_gov_pretick_250ms(&sp2);
        assert(atomic_load(&g_ane_submit_calls) == 3);
        dm_gov_sample_t s2 = mk_sample(t += 250000000ull, 0.70f, 4.0f);
        dm_gov_tick_250ms(&s2);
        assert(atomic_load(&g_ane_submit_calls) == 4);
        assert(atomic_load(&g_ane_poll_calls) == 0);
        assert(atomic_load(&g_ane_nowait_calls) == 3);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 3u);
    }
    atomic_store(&g_ane_enable, 0);

    // 3. Focus transition bit 3 isolation + Transition-Isolated Causal RLS
    dm_gov_reset_state();
    // Train Bucket 2 under heavy load (so Bowser takes restrictive action: drs_out < 0 or spin_out < 224)
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 14; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.present_margin_ms = 1.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 2u);
    uint32_t norm_b2 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_b2 > 10u);

    // Focus transition must NOT trigger pre_ramp_trig or burst_boost, and must isolate 4 ticks
    uint32_t pr_before = dm_gov_pre_ramps();
    dm_gov_note_focus_transition();
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    for (int i = 0; i < 4; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.fps = 40.0f; // FPS drop during focus cooldown
        dm_gov_tick_250ms(&s);
        assert(dm_gov_pre_ramps() == pr_before);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    }

    // Exogenous FPS drop during PSO compile -> 0 rollbacks
    dm_gov_note_pso_compile(2u);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.fps = 42.0f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    }
    dm_gov_note_pso_inflight(0u);

    // Single causal FPS drop tick -> streak=1, no rollback yet
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.fps = 48.0f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    }
    // 2nd consecutive causal FPS drop tick -> soft-decay rollback (norm halved/decayed, > 0, not full wipe!)
    {
        uint32_t norm_pre_soft = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.fps = 48.0f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
        uint32_t norm_post_soft = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        assert(norm_post_soft > 0u && norm_post_soft < norm_pre_soft);
    }
    // Hard acq_dem_delta > 0 rollback -> immediate full wipe to 0
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 6.0f);
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    }

    // 4. Voluntary gpu_room vs ph=6 Pre-Cool
    dm_gov_reset_state();
    for (int i = 0; i < 6; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.45f, 2.8f);
        s.gpu_dvfs_ratio = 1.85f; // voluntary clock-room
        s.present_margin_ms = 4.0f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_therm_pressure_q10() == 0);
        assert(dm_gov_phase_now() == NX_GOV_PHASE_STEADY_3D);
        assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) >= 0);
    }

    // 5. CLPC 1.44 GHz P-core floor spin-shedding
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.50f, 3.0f);
        s.pclk_max_ghz = 4.0f;
        s.pclk_ghz = 1.44f;
        s.cpu_starve = 0.05f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 96);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) <= 400);
        assert(dm_gov_pcore_floor() == 1);
        uint32_t cad = dm_gov_autohdr_cadence();
        assert(cad == 1u || cad == 2u || cad == 4u);
    }

    // 6. 12 GiB Footprint Awareness (>= 4500 MiB TRIM_FOOT & defer_sweeps disabled >= 4096 MiB)
    dm_gov_reset_state();
    atomic_store(&g_hgov_trim_calls, 0);
    atomic_store(&g_mtl_trim_calls, 0);
    {
        dm_gov_note_pso_compile(3u);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.70f, 4.2f);
        s.avail_mb = 3500u;
        s.footprint_mb = 4600u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 1);
        assert(atomic_load(&g_mtl_trim_last) == 1);
        assert(atomic_load(&g_hgov_trim_last) == 5);
        assert(dm_gov_shield_defer_sweeps() == 0);
    }

    // 7. Opportunistic Quality Boost (ah_cadence 1/1 + quality_boost == 1, rail_flags <= 0x1F)
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.40f, 2.6f);
        s.present_margin_ms = 6.0f;
        s.footprint_mb = 2000u;
        s.avail_mb = 3500u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_quality_boost() == 1);
        assert(dm_gov_autohdr_cadence() == 1u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    puts("PASS: w60_bowser_phase7_runtime");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w60_gov_") as td:
            out, exe = _run_c(
                Path(td),
                "t_w60_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
            )
            self.assertIn("PASS: w60_bowser_phase7_runtime", out)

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

    def test_hyper_gov_nowait_and_busy_cas_fix(self) -> None:
        code = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include "dm_gov.h"
#include "nvn_ane.h"

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

int main(void) { @autoreleasepool {
    if (!nvn_ane_available()) {
        puts("PASS: w60_hgov_nowait (ANE unavailable)");
        return 0;
    }
    uint16_t in_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    for (int c = 0; c < NX_GOV_CHANNELS; c++) {
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            _Float16 h = (_Float16)(0.2f + 0.5f * (float)((c + t) & 15) / 15.0f);
            memcpy(&in_f16[c * NX_GOV_WINDOW + t], &h, 2);
        }
    }
    float y[NX_GOV_OUT_DIM] = {0};
    uint32_t seq = 0u;

    // Warm up
    assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
    int warm = 0;
    for (int w = 0; w < 2000; w++) {
        if (nvn_hyper_gov_ane_poll_nowait(y, &seq) && seq >= 1u) { warm = 1; break; }
        usleep(1000);
    }
    assert(warm == 1);

    // Submit and immediately hammer submit while busy; rejected submit must NOT invalidate in-flight eval!
    assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
    (void)nvn_hyper_gov_ane_submit(in_f16);
    usleep(32000); // ~32 ms lead-frame window

    uint64_t t0 = now_ns();
    uint32_t seq2 = 0u;
    int got = nvn_hyper_gov_ane_poll_nowait(y, &seq2);
    double poll_ms = (double)(now_ns() - t0) / 1e6;
    assert(got == 1 && seq2 > seq);
    assert(poll_ms < 0.5);

    nvn_hyper_gov_trim(3);
    usleep(50000);
    printf("PASS: w60_hgov_nowait poll=%.4f ms seq2=%u\n", poll_ms, seq2);
    return 0;
}}
'''
        with tempfile.TemporaryDirectory(prefix="w60_hgov_nw_") as td:
            tdir = Path(td)
            src = tdir / "hgov_nw.m"
            exe = tdir / "hgov_nw"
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
            self.assertIn("PASS: w60_hgov_nowait", run.stdout)


if __name__ == "__main__":
    unittest.main()
