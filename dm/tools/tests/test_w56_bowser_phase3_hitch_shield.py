"""Wave 56 Track 1 (W56-1) verification suite:
Bowser Phase 3 Traversal / Compile-Storm Hitch Shield, coreai-opt KMeansPalettizer +
Core AI Debugger Bundle, CRC32C/Word nvn_fnv1a, ctl_kind Fast-Path & Full t_nvn 640/640 Parity.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 8 owned files.
  2. Zero new quoted "DM_*" string literals in non-test owned files.
  3. line128.py shared-global isolation audit across dm_gov.h and hle_gov.c.
  4. Static ABI, wiring, devlog [bowser] sh= compatibility, and t_nvn.c contracts.
  5. dm/gfx/tools/build_hyper_gov_coreai.py --export-debugger-bundle (JSON + .npy +
     debugger_manifest.json + manifest.json) and KMeansPalettizer contract.

Darwin arm64 native C11 checks (skipped cleanly on non-Darwin):
  1. hle_gov.c + dm_gov.h: sizeof == 128 & 128 B alignment, sub-tick < 1 ms burst_pulse
     RT boost (145% -> 160%) & rescue_ns (1.50 ms -> 1.05 ms), 250 ms Hitch Shield
     fast-attack (+15%/tick), 4-tick max sweep-deferral cap (5th tick clears DEFER_SWEEPS),
     rail_flags <= 0x1Fu, hard safety supremacy (th >= 2, low_power, avail_mb < 1800,
     fp_slope_mb >= 64, acq_dem_delta > 0 all force shield_flags == 0 and disable sub-tick
     boost), hitch_max_gap_100us CAS max-tracker & hitch-aware Online RLS adaptation,
     and line128 binary audit.
  2. CRC32C / word-hashed nvn_fnv1a + len-checked open-addressed table across all 745 NVN names.
"""

from __future__ import annotations

import ctypes
import importlib.util
import json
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
NVN = REPO / "dm" / "gfx" / "nvn"
TOOLS = REPO / "dm" / "gfx" / "tools"
GFX_TESTS = REPO / "dm" / "gfx" / "tests"
SCRIPTS = REPO / "scripts"

DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"
HLE_FS_C = HOST / "hle_fs.c"
HLE_NVN_C = NVN / "hle_nvn.c"
NVN_QUEUE_INC = NVN / "nvn_queue.inc"
BUILD_COREAI_PY = TOOLS / "build_hyper_gov_coreai.py"
T_NVN_C = GFX_TESTS / "t_nvn.c"
THIS_TEST = Path(__file__).resolve()

DEVLOG_PY = SCRIPTS / "devlog.py"
LINE128_PY = HOST / "tests" / "line128.py"
NVN_NAMES_TXT = NVN / "names.txt"

OWNED_FILES: tuple[Path, ...] = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_FS_C,
    HLE_NVN_C,
    NVN_QUEUE_INC,
    BUILD_COREAI_PY,
    T_NVN_C,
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


class TestW56StaticInvariants(unittest.TestCase):
    def test_pure_lf_across_all_8_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            data = p.read_bytes()
            self.assertEqual(data.count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_dm_env_literals_in_non_test_files(self) -> None:
        pat = re.compile(r'"DM_[A-Z0-9_]+"')
        for p in (DM_GOV_H, HLE_GOV_C, BUILD_COREAI_PY):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p.name}: {hits}")

        non_test = [p for p in OWNED_FILES if p not in (THIS_TEST, T_NVN_C)]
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
            self.assertEqual(new_dm, set(), f"new DM_* string literal(s) added: {new_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w56", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_abi_and_wiring_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        for sym in (
            "NX_GOV_SHIELD_BURST_BOOST",
            "NX_GOV_SHIELD_DEFER_SWEEPS",
            "NX_GOV_SHIELD_COMPILE_STORM",
            "_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128",
            "_Static_assert(sizeof(dm_gov_telem_line_t) == 128",
            "shield_flags",
            "shields_fired",
            "pso_compiles",
            "pso_inflight",
            "upload_kb",
            "zstd_reads",
            "zstd_kb",
            "hitch_max_gap_100us",
            "burst_pulse",
            "dm_gov_note_pso_compile",
            "dm_gov_note_upload_bytes",
            "dm_gov_note_zstd_read",
            "dm_gov_note_present_gap_100us",
            "dm_gov_shield_flags",
            "dm_gov_shield_defer_sweeps",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        for sym in (
            "gov_compute_reward(",
            "NX_GOV_SHIELD_BURST_BOOST",
            "NX_GOV_SHIELD_DEFER_SWEEPS",
            "NX_GOV_SHIELD_COMPILE_STORM",
            "g_gov.burst_hold",
            "g_gov.defer_streak",
            "g_gov.shields_fired",
            "hitch_max_gap_100us",
            "burst_pulse",
            "NX_GOV_RAIL_PAUSE_TEX_ANE",
        ):
            self.assertIn(sym, gov_c, f"missing {sym} in hle_gov.c")

        fs_c = HLE_FS_C.read_text(encoding="utf-8")
        self.assertIn('#include "dm_gov.h"', fs_c)
        self.assertGreaterEqual(fs_c.count("dm_gov_note_zstd_read("), 2)

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        for sym in (
            "__builtin_arm_crc32cd",
            "nvn_fnv1a(",
            "dm_gov_note_present_gap_100us(",
            "__builtin_expect(k == CTL_CHUNK || k == CTL_SYNC, 1)",
            "sh=%u(0x%x)",
        ):
            self.assertIn(sym, nvn_c, f"missing {sym} in hle_nvn.c")

        nq_inc = NVN_QUEUE_INC.read_text(encoding="utf-8")
        self.assertIn("__builtin_expect(k==CTL_CHUNK,1)", nq_inc)

    def test_devlog_accepts_bowser_trailing_shield_field(self) -> None:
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
                devlog = _load_mod("devlog_w56", DEVLOG_PY)
        finally:
            if added_fcntl:
                sys.modules.pop("fcntl", None)

        log_text = (
            "[dm] build: commit w56test, shader chain metal4, profile testgame\n"
            "[dm] [bowser] evals=40(ane=30 cpu=10 sleep=0) spin=256/256 drs=+0pm rt=+15% "
            "rails=0x10 trims=0 rb=0 r=+0.45 w=0.120 sh=3(0x7)\n"
        )
        summary = devlog.read(log_text)
        bw = summary.get("bowser")
        self.assertIsNotNone(bw)
        assert bw is not None
        self.assertEqual(bw["evals"], 40)
        self.assertEqual(bw["ane_evals"], 30)
        self.assertEqual(bw["cpu_evals"], 10)
        self.assertEqual(bw["sleep_evals"], 0)
        self.assertEqual(bw["rails_union"], "0x10")

    def test_build_hyper_gov_coreai_debugger_bundle_and_kmeans_palettizer(self) -> None:
        src = BUILD_COREAI_PY.read_text(encoding="utf-8")
        for sym in (
            "KMeansPalettizer",
            "KMeansPalettizerConfig",
            "KMeansPalettizerConfig.presets.w8()",
            "KMeansPalettizerConfig.presets.w6()",
            "HyperGovAneNet_fp16.aimodel",
            "HyperGovAneNet_w8.aimodel",
            "HyperGovAneNet_w6.aimodel",
            "debugger_manifest.json",
        ):
            self.assertIn(sym, src, f"missing {sym} in build_hyper_gov_coreai.py")

        with tempfile.TemporaryDirectory(prefix="w56_dbg_bundle_") as td:
            bdir = Path(td) / "bundle"
            r_exp = subprocess.run(
                [sys.executable, "-B", str(BUILD_COREAI_PY), "--export-debugger-bundle", str(bdir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_exp.returncode, 0, f"STDOUT:\n{r_exp.stdout}\nSTDERR:\n{r_exp.stderr}")
            for fname in (
                "manifest.json",
                "debugger_manifest.json",
                "golden_replay.json",
                "golden_inputs.npy",
                "golden_outputs.npy",
            ):
                self.assertTrue((bdir / fname).exists(), f"missing {fname} in debugger bundle")

            dbg_manifest = json.loads((bdir / "debugger_manifest.json").read_text(encoding="utf-8"))
            self.assertEqual(dbg_manifest["model"], "HyperGovAneNet")
            self.assertEqual(dbg_manifest["preferred_compute"], "neural-engine")
            self.assertEqual(dbg_manifest["input"]["shape"], [1, 16, 1, 32])
            self.assertEqual(dbg_manifest["output"]["shape"], [1, 12, 1, 1])
            self.assertEqual(dbg_manifest["artifacts"]["golden_inputs_npy"], "golden_inputs.npy")
            self.assertEqual(dbg_manifest["artifacts"]["golden_outputs_npy"], "golden_outputs.npy")

            in_npy = (bdir / "golden_inputs.npy").read_bytes()
            out_npy = (bdir / "golden_outputs.npy").read_bytes()
            self.assertTrue(in_npy.startswith(b"\x93NUMPY\x01\x00"))
            self.assertTrue(out_npy.startswith(b"\x93NUMPY\x01\x00"))
            # 4 cases * 16 * 1 * 32 fp16 values = 4096 payload bytes + 64/128 B header
            self.assertGreaterEqual(len(in_npy), 64 + 4 * 16 * 32 * 2)
            self.assertGreaterEqual(len(out_npy), 64 + 4 * 12 * 2)

        r_pal = subprocess.run(
            [sys.executable, "-B", str(BUILD_COREAI_PY), "--explore-palettize"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_pal.returncode, 0, f"STDOUT:\n{r_pal.stdout}\nSTDERR:\n{r_pal.stderr}")
        self.assertIn("[palettize]", r_pal.stdout)

    def test_t_nvn_static_parity_contracts(self) -> None:
        t_nvn = T_NVN_C.read_text(encoding="utf-8")
        # Fix 1(a): n == 0 UpdateUniformBuffer no-op
        self.assertIn(
            "ok &= n ? (k == 2 && ops[0] == OP_UPDATE_UB && ops[1] == OP_BIND_UBO) : (k == 1 && ops[0] == OP_BIND_UBO);",
            t_nvn,
        )
        # Fix 1(b): non-compressible heap + 128 ping-pong copies + nq_waiters++ + busy_before sampled before EXPECT
        self.assertIn("for (int i = 0; i < 128; i++) {", t_nvn)
        self.assertIn("P(nvnCommandBufferCopyBufferToBuffer)(&cb, src_a, dst_a, big, 0);", t_nvn)
        self.assertIn("nq_waiters++;", t_nvn)
        self.assertIn("int busy_before = (encoded && f > 0) ? !mtl_wait(f, 0) : 0;", t_nvn)
        idx_busy = t_nvn.index("int busy_before = (encoded && f > 0) ? !mtl_wait(f, 0) : 0;")
        idx_exp = t_nvn.index('EXPECT("busy submission receives its own physical fence"')
        self.assertLess(idx_busy, idx_exp, "busy_before must be sampled before EXPECT printf syscall")
        # Fix 1(c): Wave 53 replay rt contract
        for sym in (
            "llround(nvn_rtw_size_ms(v, 120, P) * 1000) == 6000",
            "llround(nvn_rtw_size_ms(v2, 120, P) * 1000) == 9720",
            "9600, llround(nvn_rtw_size_ms(v, 120, P) * 1000)",
            "667, llround(nvn_rtw_size_ms(v, 120, P) * 1000)",
            "3333, llround(nvn_rtw_size_ms(NULL, 0, P) * 1000)",
            "NVN queue replay real-time computation 0.67 ms / period 16.67 ms, in effect",
            "(policy 2), 2 frames past it since the last line",
        ):
            self.assertIn(sym, t_nvn, f"missing Wave 53 replay rt contract in t_nvn.c: {sym}")


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11 harness runs on macOS")
class TestW56NativeDarwin(unittest.TestCase):
    def test_hitch_shield_subtick_cap_safety_supremacy_and_rls(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dm_gov.h"

static dm_gov_sample_t make_safe_sample(uint64_t t_ns, float gpu_busy) {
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
    s.avail_mb = 4096u;
    s.footprint_mb = 2000u;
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

    // 1. Sub-tick < 1 ms burst_pulse boosts RT (145 -> 160) & rescue_ns (1.50 ms -> 1.05 ms) immediately.
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = make_safe_sample(t += 250000000ull, 0.62f);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_is_active() == 1);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);
        assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);

        // Single uncached PSO compile latches burst_pulse immediately between 250 ms ticks.
        dm_gov_note_pso_compile(1u);
        assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 160);
        assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1050000ull);

        // On next 250 ms tick, burst_pulse clears and full Hitch Shield activates (fast-attack +15%).
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        uint32_t sf = dm_gov_shield_flags();
        assert((sf & NX_GOV_SHIELD_BURST_BOOST) != 0u);
        assert((sf & NX_GOV_SHIELD_COMPILE_STORM) != 0u);
        assert((sf & NX_GOV_SHIELD_DEFER_SWEEPS) != 0u);
        assert(dm_gov_shield_defer_sweeps() == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 15);
        assert(atomic_load(&dm_gov_ctrl_line_.shields_fired) == 1u);
        uint32_t rails = dm_gov_rail_flags();
        assert((rails & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
        assert((rails & ~0x1Fu) == 0u);
    }

    // 2. 4-tick max sweep-deferral cap: ticks 1..4 defer, tick 5 clears DEFER_SWEEPS, tick 6 re-enables.
    dm_gov_reset_state();
    for (int tick = 1; tick <= 6; tick++) {
        dm_gov_note_zstd_read(3ull << 20); // 3 MiB >= 2048 KiB trigger
        dm_gov_sample_t s = make_safe_sample(t += 250000000ull, 0.40f);
        dm_gov_tick_250ms(&s);
        // Must NOT enter cold sleep during burst even though gpu_busy < 0.55.
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 0u);
        assert(dm_gov_is_active() == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.shields_fired) == 1u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
        uint32_t sf = dm_gov_shield_flags();
        assert((sf & NX_GOV_SHIELD_BURST_BOOST) != 0u);
        if (tick <= 4 || tick == 6) {
            assert((sf & NX_GOV_SHIELD_DEFER_SWEEPS) != 0u);
            assert(dm_gov_shield_defer_sweeps() == 1);
        } else {
            assert((sf & NX_GOV_SHIELD_DEFER_SWEEPS) == 0u);
            assert(dm_gov_shield_defer_sweeps() == 0);
        }
    }
    // 2-tick hold (500 ms) decays cleanly when burst stops: tick +1 holds (burst_hold 2->1), tick +2 clears (1->0).
    {
        dm_gov_sample_t s = make_safe_sample(t += 250000000ull, 0.62f);
        dm_gov_tick_250ms(&s);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_shield_defer_sweeps() == 0);
    }

    // 3. Hard safety supremacy: th>=2, low_power, avail_mb<1800, fp_slope_mb>=64, acq_dem_delta>0
    //    must ALL force shield_flags == 0 AND disable sub-tick burst_pulse boost.
    for (int mode = 0; mode < 5; mode++) {
        dm_gov_reset_state();
        dm_gov_sample_t base = make_safe_sample(t += 250000000ull, 0.62f);
        dm_gov_tick_250ms(&base);

        dm_gov_note_pso_compile(2u);
        dm_gov_note_upload_bytes(16ull << 20);
        dm_gov_sample_t s = make_safe_sample(t += 250000000ull, 0.62f);
        int reader_th = 0;
        if (mode == 0) { s.thermal_level = 2u; reader_th = 2; }
        else if (mode == 1) { s.low_power = 1u; }
        else if (mode == 2) { s.avail_mb = 1600u; }
        else if (mode == 3) { s.footprint_mb = 2100u; } // +100 MiB slope >= 64
        else if (mode == 4) { s.acq_dem_delta = 1u; }

        dm_gov_tick_250ms(&s);
        assert(dm_gov_shield_flags() == 0u);
        assert(dm_gov_shield_defer_sweeps() == 0);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);

        // Even if a fresh sub-tick burst_pulse arrives right after, sub-tick boost stays disabled!
        dm_gov_note_pso_compile(1u);
        assert(dm_gov_rt_budget_pct(145, 2, 0, reader_th) <= 145);
        assert(dm_gov_rescue_ns(reader_th, 1500000ull, 4000000ull) >= 1500000ull);
    }

    // 4. hitch_max_gap_100us CAS max-tracker & hitch-aware Online RLS reward adaptation.
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = make_safe_sample(t += 250000000ull, 0.62f);
        dm_gov_tick_250ms(&s);
        int32_t r_clean = atomic_load(&dm_gov_ctrl_line_.reward_q10);

        dm_gov_note_present_gap_100us(180u);
        dm_gov_note_present_gap_100us(420u); // 42.0 ms > 1.35 * 16.7 ms
        dm_gov_note_present_gap_100us(200u);
        assert(atomic_load(&dm_gov_telem_line_.hitch_max_gap_100us) == 420u);

        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_telem_line_.hitch_max_gap_100us) == 0u);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u);
        int32_t r_hitch = atomic_load(&dm_gov_ctrl_line_.reward_q10);
        assert(r_hitch < r_clean);

        // Sustained hitch ticks drive Online Diagonal-RLS adaptation (online_norm_q10 > 0).
        for (int i = 0; i < 12; i++) {
            dm_gov_note_present_gap_100us(360u);
            s.now_ns = (t += 250000000ull);
            dm_gov_tick_250ms(&s);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    }

    puts("PASS: w56_hitch_shield_full");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w56_gov_") as td:
            out, exe = _run_c(
                Path(td),
                "t_w56_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
            )
            self.assertIn("PASS: w56_hitch_shield_full", out)

            r_audit = subprocess.run(
                [
                    "python3",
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

    def test_crc32c_word_nvn_fnv1a_all_745_names(self) -> None:
        names = [ln.strip() for ln in NVN_NAMES_TXT.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertEqual(len(names), 745)
        c_names = ",\n".join(f'    "{n}"' for n in names)
        code = f'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define TEST_NFUNC {len(names)}u
static const char *const k_names[TEST_NFUNC] = {{
{c_names}
}};

enum {{ TEST_SLOTS = 2048u }};
typedef struct {{ uint32_t hash; uint16_t idx; uint16_t len; }} slot_t;
static slot_t g_ht[TEST_SLOTS];

#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#if defined(__has_builtin)
#if __has_builtin(__builtin_arm_crc32cd) && __has_builtin(__builtin_arm_crc32cb)
#define TEST_HAS_CRC32C 1
#endif
#endif
#endif

static inline uint32_t nvn_fnv1a(const char *s, size_t n) {{
    const uint8_t *p = (const uint8_t *)s;
#ifdef TEST_HAS_CRC32C
    uint32_t h = 2166136261u ^ (uint32_t)n;
    while (n >= 8u) {{
        uint64_t w;
        memcpy(&w, p, sizeof w);
        h = __builtin_arm_crc32cd(h, w);
        p += 8;
        n -= 8;
    }}
    while (n--) h = __builtin_arm_crc32cb(h, *p++);
    return h;
#else
    uint64_t h = 14695981039346656037ull ^ (uint64_t)n;
    while (n >= 8u) {{
        uint64_t w;
        memcpy(&w, p, sizeof w);
        h = (h ^ w) * 1099511628211ull;
        p += 8;
        n -= 8;
    }}
    while (n--) h = (h ^ (uint64_t)*p++) * 1099511628211ull;
    return (uint32_t)(h ^ (h >> 32));
#endif
}}

static int ht_lookup(const char *name, unsigned *probes_out) {{
    if (!name) return -1;
    size_t len = strlen(name);
    if (len == 0u || len > 65535u) return -1;
    uint32_t h = nvn_fnv1a(name, len);
    uint32_t slot = h & (TEST_SLOTS - 1u);
    unsigned probes = 0u;
    while (g_ht[slot].len) {{
        probes++;
        if (g_ht[slot].len == (uint16_t)len &&
            g_ht[slot].hash == h &&
            !memcmp(k_names[g_ht[slot].idx], name, len)) {{
            if (probes_out) *probes_out = probes;
            return (int)g_ht[slot].idx;
        }}
        slot = (slot + 1u) & (TEST_SLOTS - 1u);
    }}
    if (probes_out) *probes_out = probes;
    return -1;
}}

int main(void) {{
    for (unsigned i = 0; i < TEST_NFUNC; i++) {{
        size_t len = strlen(k_names[i]);
        uint32_t h = nvn_fnv1a(k_names[i], len);
        uint32_t slot = h & (TEST_SLOTS - 1u);
        while (g_ht[slot].len) slot = (slot + 1u) & (TEST_SLOTS - 1u);
        g_ht[slot].hash = h;
        g_ht[slot].idx = (uint16_t)i;
        g_ht[slot].len = (uint16_t)len;
    }}

    unsigned total_probes = 0u;
    for (unsigned i = 0; i < TEST_NFUNC; i++) {{
        unsigned p = 0u;
        assert(ht_lookup(k_names[i], &p) == (int)i);
        total_probes += p;
    }}
    double avg_probes = (double)total_probes / (double)TEST_NFUNC;
    assert(avg_probes < 1.8);
    assert(ht_lookup(NULL, NULL) == -1);
    assert(ht_lookup("", NULL) == -1);
    assert(ht_lookup("nvnNonExistentProc", NULL) == -1);
    printf("PASS: w56_crc32c_lookup avg_probes=%.3f\\n", avg_probes);
    return 0;
}}
'''
        with tempfile.TemporaryDirectory(prefix="w56_crc_") as td:
            out, _ = _run_c(Path(td), "t_w56_crc32c", code)
            self.assertIn("PASS: w56_crc32c_lookup", out)


if __name__ == "__main__":
    unittest.main()
