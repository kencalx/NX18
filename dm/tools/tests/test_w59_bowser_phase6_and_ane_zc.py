"""Wave 59 Track 1 verification suite:
  1. Bowser Phase 6 (dm_gov.h, hle_gov.c, hle_fs.c, hle_oodle.c, hle_nvn.c):
     - Predictive pre-ramp shield (NX_GOV_SHIELD_PRE_RAMP), streaming accumulation,
       topology jump trigger, cold-sleep fast-wake bridge, and early pre-ramp tick.
     - Per-scene topology RLS context buckets (0..3) with 2-tick hysteresis, bucket-matched
       eligibility updates, combined Frobenius norm cap, and rollback zeroing.
     - Leaky excess-watt joule-integral + CLPC clock-droop smooth pre-cooling (2:1 Schmitt).
     - Dynamic AutoHdrGainNet cadence publication (1/1 standalone, 1/2 light 3D, 1/4 loaded/sleep).
  2. SMO Lean-Mode Observability & GPU Probe Fix (hle_nvn.c):
     - Decoupled Bowser GPU probe (1 Hz active, 4 s cold-sleeping when DM_GPU_PROBE unset).
     - [bowser] summary line in lean_summary() + trailing pr/ahc/bkt/tp in bowser_log_tick().
  3. Full 5-Model ANE Zero-Copy (nvn_ane.h, nvn_ane.m, nvn_hyper_gov.m, nvn_tex_ane.inc, nvn_ndve.inc):
     - nvn_ane_get_stats(), strict 64 B output row alignment for can_zc, 64 B input bounce guard.
     - HyperGovAneNet 32-FP16 strided zero-copy staging + ready/unload logs + zc_hits counter.
     - tex_ane 16 KiB dual-plane alignment + cache clear before free + PRE_RAMP throttle/pause.
     - NDVE 16 KiB-rounded buffers + nvn_ane_eval_f16_strided(960) + ane_zc_hits counter.
  4. Dynamic AutoHdrGainNet Cadence (nvn_autohdr.inc):
     - dm_gov_autohdr_cadence() steady-scene cadence with 0-frame autohdr_stat_t flash/cut wakeup.
"""
from __future__ import annotations

import ctypes
import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
TOOLS_DIR = REPO / "dm" / "tools"

DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HLE_FS_C = HOST_DIR / "hle_fs.c"
HLE_OODLE_C = HOST_DIR / "hle_oodle.c"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_HYPER_GOV_M = NVN_DIR / "nvn_hyper_gov.m"
NVN_ANE_H = NVN_DIR / "nvn_ane.h"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
NVN_AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
NVN_NDVE_INC = NVN_DIR / "nvn_ndve.inc"
NVN_TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
THIS_TEST = Path(__file__).resolve()

LINE128_PY = HOST_DIR / "tests" / "line128.py"
ENV_SWITCHES_PY = TOOLS_DIR / "env_switches.py"
DEVLOG_PY = REPO / "scripts" / "devlog.py"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_FS_C,
    HLE_OODLE_C,
    HLE_NVN_C,
    NVN_HYPER_GOV_M,
    NVN_ANE_H,
    NVN_ANE_M,
    NVN_AUTOHDR_INC,
    NVN_NDVE_INC,
    NVN_TEX_ANE_INC,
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


class TestW59StaticContracts(unittest.TestCase):
    def test_pure_lf_all_12_owned_files(self) -> None:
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

        pat = re.compile(r'"DM_[A-Z0-9_]+"')
        for p in (DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M, NVN_ANE_H, NVN_ANE_M):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p}: {hits}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w59", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M, NVN_ANE_H, NVN_ANE_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_dm_gov_h_phase6_abi_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        # Strictly 5 rail bits (never bit 5)
        self.assertNotIn("1u << 5", gov_h)
        for sym in (
            "NX_GOV_SHIELD_PRE_RAMP       = 1u << 3",
            "_Atomic uint32_t pre_ramps;",
            "_Atomic uint32_t ah_cadence;",
            "_Atomic uint32_t scene_bucket;",
            "_Atomic int32_t  therm_pressure_q10;",
            "_Atomic uint32_t stream_win_kb;",
            "_Atomic uint32_t pre_ramp_pulse;",
            "_Atomic uint32_t topo_passes;",
            "_Atomic uint32_t topo_draws;",
            "_Atomic uint32_t topo_args_enc;",
            "_Atomic uint32_t pre_ramp_inhibit;",
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "static inline void dm_gov_note_streaming_bytes(uint64_t bytes)",
            "static inline void dm_gov_note_scene_topology(",
            "static inline uint32_t dm_gov_autohdr_cadence(void)",
            "static inline uint32_t dm_gov_pre_ramps(void)",
            "static inline uint32_t dm_gov_scene_bucket(void)",
            "static inline int32_t dm_gov_therm_pressure_q10(void)",
            "static inline int dm_gov_is_cold_sleeping(void)",
            "dm_gov_note_streaming_bytes(bytes >> 2);",
            "dm_gov_note_streaming_bytes(bytes);",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        bb_fn = _extract_fn(gov_h, "static inline int dm_gov_burst_boost_active_(int th)")
        self.assertIn("cold_wake", bb_fn)
        self.assertIn("acq_demotions", bb_fn)
        self.assertIn("NX_GOV_SHIELD_PRE_RAMP", bb_fn)
        self.assertIn("pre_ramp_pulse", bb_fn)

    def test_fs_oodle_streaming_hooks(self) -> None:
        fs_c = HLE_FS_C.read_text(encoding="utf-8")
        self.assertIn("got >= (64u << 10)", fs_c)
        self.assertIn("got >= (512u << 10)", fs_c)
        self.assertIn("dm_gov_note_streaming_bytes((uint64_t)got);", fs_c)
        self.assertNotIn('HLE_FORCE("ZSTD_decompressDCtx"', fs_c)

        oodle_c = HLE_OODLE_C.read_text(encoding="utf-8")
        self.assertIn("got >= (256 << 10)", oodle_c)
        self.assertIn("got >= (32 << 10)", oodle_c)
        self.assertIn("dm_gov_note_streaming_bytes((uint64_t)got);", oodle_c)

    def test_hle_gov_c_phase6_contracts(self) -> None:
        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "NX_GOV_CACHE_VERSION      = 2u",
            "_Static_assert(sizeof(gov_cache_blob_t) == 208",
            "gov_clampf((float)(s->now_ns - g_gov.prev_tick_ns) / 250000000.0f, 0.25f, 8.0f)",
            "dt_ticks > 1.5f || dt_ticks < 0.85f",
            "stream_win_kb",
            "pre_ramp_pulse",
            "pre_ramp_inhibit",
            "NX_GOV_SHIELD_PRE_RAMP",
            "W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM]",
            "elig_bucket[NX_GOV_ELIG_DEPTH]",
            "g_gov.q_excess_j",
            "g_gov.dvfs_fast",
            "g_gov.pclk_fast",
            "g_gov.precool_active",
            "atomic_store_explicit(&dm_gov_ctrl_line_.pre_ramps",
            "atomic_store_explicit(&dm_gov_ctrl_line_.ah_cadence",
            "atomic_store_explicit(&dm_gov_ctrl_line_.scene_bucket",
            "atomic_store_explicit(&dm_gov_ctrl_line_.therm_pressure_q10",
            "if (dm_fs_memory_pressure) dm_fs_memory_pressure(1);",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")
        self.assertNotIn("dm_fs_memory_pressure(2)", gov_c)

    def test_hle_nvn_observability_probe_and_preramp_contracts(self) -> None:
        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        for sym in (
            "ph=%u hb=%u adm=0x%x pr=%u ahc=%u bkt=%u tp=%d",
            "[bowser] summary at %.0f s: evals=%u(ane=%u cpu=%u sleep=%u) ph=%u pr=%u sh=%u trims=%u rb=%u ahc=1/%u r=%+.2f w=%.3f adm=0x%x",
            "dm_gov_is_cold_sleeping()",
            "4000000000ull",
            "static void gov_early_pre_ramp_tick(uint64_t frame)",
            "62500000ull",
            "500000000ull",
            "gov_early_pre_ramp_tick(o->presents);",
            "dm_gov_note_scene_topology(",
        ):
            self.assertIn(sym, nvn_c, f"missing {sym} in hle_nvn.c")

        # Verify devlog.py parses the extended [bowser] format without regression.
        added_fcntl = False
        if "fcntl" not in sys.modules and importlib.util.find_spec("fcntl") is None:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
            added_fcntl = True
        orig_cdll = ctypes.CDLL

        def _fake_cdll(name, *args, **kwargs):
            if not IS_DARWIN and isinstance(name, str) and name.endswith(".dylib"):
                return mock.MagicMock()
            return orig_cdll(name, *args, **kwargs)

        try:
            with mock.patch.object(ctypes, "CDLL", side_effect=_fake_cdll):
                devlog = _load_mod("devlog_w59", DEVLOG_PY)
        finally:
            if added_fcntl:
                sys.modules.pop("fcntl", None)

        log_text = (
            "[dm] build: commit w59test, shader chain metal4, profile testgame\n"
            "[dm] [bowser] evals=80(ane=60 cpu=12 sleep=8) spin=200/256 drs=-25pm rt=+15% "
            "rails=0x11 trims=1 rb=0 r=+0.42 w=0.180 sh=4(0x9) ph=3 hb=0 adm=0x7 pr=2 ahc=4 bkt=2 tp=614\n"
            "[dm] [bowser] summary at 60 s: evals=80(ane=60 cpu=12 sleep=8) ph=3 pr=2 sh=4 trims=1 rb=0 ahc=1/4 r=+0.42 w=0.180 adm=0x7\n"
        )
        summary = devlog.read(log_text)
        bw = summary.get("bowser")
        self.assertIsNotNone(bw)
        assert bw is not None
        self.assertEqual(bw["evals"], 80)
        self.assertEqual(bw["ane_evals"], 60)
        self.assertEqual(bw["cpu_evals"], 12)
        self.assertEqual(bw["sleep_evals"], 8)
        self.assertEqual(bw["trims"], 1)
        self.assertEqual(bw["rails_union"], "0x11")

    def test_five_model_ane_zerocopy_and_autohdr_cadence_contracts(self) -> None:
        ane_h = NVN_ANE_H.read_text(encoding="utf-8")
        self.assertIn("void nvn_ane_get_stats(", ane_h)
        self.assertIn("void nvn_ane_clear_cache(", ane_h)

        ane_m = NVN_ANE_M.read_text(encoding="utf-8")
        for sym in (
            "_Atomic uint64_t eval_count;",
            "_Atomic uint64_t in_zc_hits;",
            "_Atomic uint64_t out_zc_hits;",
            "void *in_bounce;",
            "void nvn_ane_get_stats(",
            "const int out_row_aligned = (((size_t)out_rs * 2u) % 64u) == 0u;",
            "const int in_aligned = (((uintptr_t)in_f16 & 63u) == 0u);",
        ):
            self.assertIn(sym, ane_m, f"missing {sym} in nvn_ane.m")

        hgov = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        for sym in (
            "uint16_t in_stage[2][512];",
            "uint16_t out_stage[2][384];",
            "nvn_ane_eval_f16_strided(",
            "nvn_ane_eval_f16(",
            "uint64_t nvn_hyper_gov_ane_zc_hits(void)",
            "QOS_CLASS_USER_INITIATED",
            "QOS_CLASS_UTILITY",
            "HyperGovAneNet ready on dedicated ANE",
            "HyperGovAneNet unloaded on background trim",
        ):
            self.assertIn(sym, hgov, f"missing {sym} in nvn_hyper_gov.m")
        self.assertNotIn("extern int nvn_ane_eval_f16_aligned(", hgov)
        self.assertNotIn("dispatch_sync(", hgov)

        tex = NVN_TEX_ANE_INC.read_text(encoding="utf-8")
        self.assertNotIn("nvn_ane_eval_f16_aligned(", tex)
        self.assertGreaterEqual(tex.count("nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh)"), 2)
        self.assertIn("posix_memalign(&p, 16384u, aligned_bytes)", tex)
        self.assertIn("_Float16 *out_f16 = tile_buf + plane * 4u;", tex)
        self.assertIn("if (m && nvn_ane_clear_cache) nvn_ane_clear_cache(m);", tex)
        self.assertIn("if ((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u) return 1;", tex)
        self.assertIn("if ((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u) return 0;", tex)

        ndve = NVN_NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("_Atomic uint64_t ane_zc_hits;", ndve)
        self.assertIn("+ 16383u) & ~(size_t)16383u", ndve)
        self.assertIn("nvn_ane_eval_f16_strided(model, in_b.contents, shu, 960u,", ndve)

        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        for sym in (
            "dm_gov_autohdr_cadence()",
            "g_ah_steady_streak",
            "g_ah_cadence_skips",
            "st->sum_hi_q10 / st->total_cnt",
            "ldiff > 10 || hdiff > 14 || shdiff > 16",
            "ane_pack_slot = -1;",
            "mpp_cad_skip",
        ):
            self.assertIn(sym, ah, f"missing {sym} in nvn_autohdr.inc")


@unittest.skipUnless(IS_DARWIN, "native Darwin C11/ObjC/CoreML tests run on macOS arm64")
class TestW59DarwinNative(unittest.TestCase):
    def test_bowser_phase6_runtime_logic(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "dm_gov.h"

static _Atomic uint32_t g_pkg_hash = 0x59595959u;
uint32_t nvn_hyper_gov_pkg_hash32(void) { return atomic_load(&g_pkg_hash); }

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

    // 1. Zero-init passthrough invariants
    dm_gov_reset_state();
    assert(dm_gov_autohdr_cadence() == 1u);
    assert(dm_gov_pre_ramps() == 0u);
    assert(dm_gov_scene_bucket() == 0u);
    assert(dm_gov_therm_pressure_q10() == 0);
    assert(dm_gov_is_cold_sleeping() == 0);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);

    // 2. Cold-sleep fast-wake bridge + safety gates
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.30f, 2.5f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_cold_sleeping() == 1);
    assert(dm_gov_is_active() == 0);
    assert(dm_gov_autohdr_cadence() == 4u);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);

    // Trigger >= 2048 KiB streaming during cold sleep -> instant fast-wake!
    dm_gov_note_streaming_bytes(1024ull << 10);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    dm_gov_note_streaming_bytes(1024ull << 10);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1050000ull);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 160);
    // Thermal >= 1 or OS memory pressure blocks fast-wake immediately
    assert(dm_gov_rescue_ns(1, 1500000ull, 4000000ull) == 1500000ull);
    dm_gov_note_os_memory_pressure(1);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);
    dm_gov_note_os_memory_pressure(0);

    // Next tick sees pre-ramp pulse, wakes from cold sleep, activates PRE_RAMP & pauses TEX
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.75f, 4.2f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_is_cold_sleeping() == 0);
        assert(dm_gov_is_active() == 1);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u);
        assert(dm_gov_pre_ramps() == 1u);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
        assert(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) == 0);
        assert(dm_gov_autohdr_cadence() == 4u);
    }

    // 3. Per-scene topology RLS context buckets (2-tick hysteresis + 1-tick fast jump + rollback zero)
    dm_gov_reset_state();
    // Bucket 0 baseline (topo == 0)
    for (int i = 0; i < 4; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.56f, 3.2f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 0u);
    assert(dm_gov_autohdr_cadence() == 2u);

    // Move to Bucket 1 (16 passes, 500 draws, gpu_busy 0.65) without shift trigger -> 2-tick hysteresis
    dm_gov_note_scene_topology(16u, 500u, 150u, 0);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 3.8f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_scene_bucket() == 0u); // tick 1 dwell
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_scene_bucket() == 1u); // tick 2 switches!
    }

    // Move to Bucket 2 WITH shift_trigger=1 -> immediate 1-tick switch + PRE_RAMP!
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.72f, 4.5f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_scene_bucket() == 2u);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u);
    }

    // Train in Bucket 2 then trigger rollback -> both W_online and W_ctx cleared
    for (int i = 0; i < 8; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.76f, 5.2f);
        s.present_margin_ms = 1.2f;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.76f, 5.2f);
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    }

    // 4. Leaky excess-watt joule-integral + CLPC clock-droop smooth pre-cooling (th == 0)
    dm_gov_reset_state();
    int entered_precool = 0;
    int hi_streak = 0;
    int32_t prev_drs = 0;
    for (int i = 0; i < 40; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.65f, 9.5f);
        s.present_margin_ms = 2.0f;
        s.gpu_dvfs_ratio = (i >= 10) ? 1.32f : 1.0f;
        dm_gov_tick_250ms(&s);
        int32_t d = atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm);
        if (dm_gov_therm_pressure_q10() >= 563) hi_streak++;
        else hi_streak = 0;
        if (hi_streak >= 2 && d < 0) {
            entered_precool = 1;
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_PREFER_ANE) != 0u);
            assert(dm_gov_autohdr_cadence() == 4u);
            assert(prev_drs - d <= 15); // Smooth -15 pm/tick pre-cool slew
        }
        prev_drs = d;
    }
    assert(entered_precool == 1);

    puts("PASS: w59_bowser_phase6_runtime");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w59_gov_") as td:
            out, _ = _run_c(
                Path(td),
                "t_w59_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
            )
            self.assertIn("PASS: w59_bowser_phase6_runtime", out)

    def test_hyper_gov_strided_zerocopy_and_stats(self) -> None:
        code = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "dm_gov.h"
#include "nvn_ane.h"

extern uint64_t nvn_hyper_gov_ane_zc_hits(void);

int main(void) { @autoreleasepool {
    if (!nvn_ane_available()) {
        puts("PASS: w59_hgov_zc (ANE unavailable)");
        return 0;
    }
    uint16_t in_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    for (int c = 0; c < NX_GOV_CHANNELS; c++) {
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            float v = 0.1f + 0.7f * (float)((c * 5 + t * 3) & 31) / 31.0f;
            _Float16 h = (_Float16)v;
            memcpy(&in_f16[c * NX_GOV_WINDOW + t], &h, 2);
        }
    }
    float cpu_y[NX_GOV_OUT_DIM], ane_y[NX_GOV_OUT_DIM];
    assert(nvn_hyper_gov_cpu_eval_f16(in_f16, cpu_y) == 1);

    uint32_t seq = 0, last_seq = 0;
    int got = 0;
    for (int iter = 0; iter < 6; iter++) {
        assert(nvn_hyper_gov_ane_submit(in_f16) == 1);
        for (int w = 0; w < 200; w++) {
            if (nvn_hyper_gov_ane_poll(ane_y, &seq) && seq != last_seq) {
                last_seq = seq;
                got++;
                break;
            }
            usleep(5000);
        }
    }
    assert(got >= 2);
    assert(nvn_hyper_gov_ane_zc_hits() >= 2u);
    float max_diff = 0.0f;
    for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
        float d = fabsf(cpu_y[i] - ane_y[i]);
        if (d > max_diff) max_diff = d;
    }
    assert(max_diff <= 0.02f);

    nvn_hyper_gov_trim(3);
    usleep(50000);
    puts("PASS: w59_hgov_zc");
    return 0;
}}
'''
        with tempfile.TemporaryDirectory(prefix="w59_hgov_zc_") as td:
            tdir = Path(td)
            src = tdir / "hgov_zc.m"
            exe = tdir / "hgov_zc"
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
            self.assertIn("PASS: w59_hgov_zc", run.stdout)


if __name__ == "__main__":
    unittest.main()
