"""NX 18 3.0 Four-Pillar optimizations verification for Bowser, ANE, FrameGen, and Tex-ANE.

Validates:
  - Pure LF and zero DM_* string literals in governor/ANE runtime files.
  - 128 B cache-line sizes preserved (dm_gov_ctrl_line_t, dm_gov_telem_line_t).
  - Lock-free load-before-store / load-before-RMW telemetry publishers in dm_gov.h
    and overflow-safe streaming/upload byte scaling.
  - Bowser cold-sleep thermal/power guards (precool_active, excess watts, GPU clock droop),
    watt-meter-absent clock-droop anticipation, and steady pre-stage pressure gating.
  - FrameGen fg_ane_pick_slots skipping both still-frame and cross-cut ANE packs,
    plus miss-counter isolation on intentional still/cut skips.
  - nvn_hyper_gov.m warm-rail clock short-circuit, nvn_ane.m pooled bounce buffers
    and cached strided-input fallback, and nvn_tex_ane.inc O(1) NSHashTable trim dedup.
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"

DM_GOV_H = HOST_DIR / "dm_gov.h"
HLE_GOV_C = HOST_DIR / "hle_gov.c"
HGOV_M = NVN_DIR / "nvn_hyper_gov.m"
ANE_M = NVN_DIR / "nvn_ane.m"
ANE_H = NVN_DIR / "nvn_ane.h"
FG_INC = NVN_DIR / "nvn_framegen.inc"
AH_INC = NVN_DIR / "nvn_autohdr.inc"
NDVE_INC = NVN_DIR / "nvn_ndve.inc"
TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"


def _xcode_clang_cmd() -> list[str]:
    xcode_cc = Path(
        "/Applications/Xcode.app/Contents/Developer/Toolchains/"
        "XcodeDefault.xctoolchain/usr/bin/clang"
    )
    sdk = Path(
        "/Applications/Xcode.app/Contents/Developer/Platforms/"
        "MacOSX.platform/Developer/SDKs/MacOSX.sdk"
    )
    if xcode_cc.exists() and sdk.exists():
        return [str(xcode_cc), "-isysroot", str(sdk)]
    return ["clang"]


C_HARNESS = r"""
#include <assert.h>
#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "dm_gov.h"

static dm_gov_sample_t mk_sample(uint64_t now_ns, float gpu_busy, float watts) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = now_ns;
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
    assert(sizeof(dm_gov_ctrl_line_t) == 128u);
    assert(sizeof(dm_gov_telem_line_t) == 128u);

    // 1. Load-before-store / load-before-RMW publisher correctness + bit preservation.
    dm_gov_reset_state();
    dm_gov_note_audio_rt_telemetry(120u, 1u, 1);
    dm_gov_note_audio_rt_telemetry(120u, 1u, 1);
    assert(dm_gov_audio_rt_load_q8() == 120u);
    assert(dm_gov_audio_rt_spatial_tier() == 1u);
    assert(dm_gov_audio_rt_surr_active() == 1);

    dm_gov_note_autohdr_ane(1);
    dm_gov_note_autohdr_ane(1);
    assert(dm_gov_autohdr_ane_active() == 1);
    dm_gov_note_vrr_inhibit(1);
    dm_gov_note_vrr_inhibit(1);
    assert(dm_gov_vrr_inhibited() == 1);
    dm_gov_note_clock_kick();
    dm_gov_note_clock_kick();
    dm_gov_note_os_memory_pressure(1);
    dm_gov_note_os_memory_pressure(1);
    assert(atomic_load(&dm_gov_telem_line_.os_mem_pressure) == 1u);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) != 0u);
    assert(dm_gov_audio_rt_load_q8() == 120u);
    assert(dm_gov_autohdr_ane_active() == 1);
    assert(dm_gov_vrr_inhibited() == 1);
    assert(dm_gov_take_clock_kick() == 1);
    assert(dm_gov_take_clock_kick() == 0);
    dm_gov_note_os_memory_pressure(0);
    dm_gov_note_os_memory_pressure(0);
    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) == 0u);
    dm_gov_note_autohdr_ane(0);
    dm_gov_note_vrr_inhibit(0);
    assert(dm_gov_autohdr_ane_active() == 0);
    assert(dm_gov_vrr_inhibited() == 0);

    dm_gov_note_fg_ane(10u, 2u);
    dm_gov_note_fg_ane(10u, 2u);
    assert(atomic_load(&dm_gov_telem_line_.fg_ane_hits) == 10u);
    assert(atomic_load(&dm_gov_telem_line_.fg_ane_misses) == 2u);
    dm_gov_note_ah_ane(1u);
    dm_gov_note_ah_ane(0u);
    dm_gov_note_tex_ane(2u);
    dm_gov_note_tex_ane(2u);
    assert(atomic_load(&dm_gov_telem_line_.tex_ane_inflight) == 2u);
    dm_gov_note_ndve_ane(1u);
    dm_gov_note_ndve_ane(0u);
    dm_gov_note_movie_active(1u);
    dm_gov_note_movie_active(0u);
    dm_gov_note_gpu_residency(700u, 3u);
    dm_gov_note_gpu_residency(700u, 3u);
    assert(dm_gov_gpu_res_permille() == 700u);
    assert(dm_gov_gpu_sync_stalls() == 3u);

    // 2. Overflow-safe byte-to-KiB conversion in streaming/upload/zstd publishers.
    dm_gov_reset_state();
    dm_gov_note_streaming_bytes(UINT64_MAX);
    assert(atomic_load(&dm_gov_telem_line_.stream_win_kb) == UINT32_MAX);
    assert((atomic_load(&dm_gov_telem_line_.pre_ramp_pulse) & 1u) != 0u);
    assert(atomic_load(&dm_gov_telem_line_.burst_pulse) == 1u);

    // 3. Cold-sleep blocked when eff_watts > sustain envelope even with low gpu_busy.
    dm_gov_reset_state();
    uint64_t t = 1000000000ull;
    for (int i = 0; i < 12; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.40f, 5.2f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_cold_sleeping() == 0);
    assert(dm_gov_is_active() == 1);

    // 4. Cold-sleep blocked when GPU is thermally down-clocked (gpu_dvfs_ratio >= 1.35 while above room watts).
    dm_gov_reset_state();
    for (int i = 0; i < 12; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.45f, 4.0f);
        s.gpu_dvfs_ratio = 1.60f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_cold_sleeping() == 0);

    // 5. Watt-meter-absent clock-droop anticipation still raises thermal pressure under heavy GPU load.
    dm_gov_reset_state();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 0.0f);
        s.gpu_dvfs_ratio = 1.0f;
        s.pclk_ghz = 3.9f;
        dm_gov_tick_250ms(&s);
    }
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 0.0f);
        s.gpu_dvfs_ratio = 1.75f;
        s.pclk_ghz = 2.6f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_therm_pressure_q10() > 0);

    // 6. Active precooling prevents premature 0 Hz cold sleep during a brief light dip.
    dm_gov_reset_state();
    for (int i = 0; i < 64; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.85f, 7.5f);
        s.gpu_dvfs_ratio = 1.50f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_precooling() == 1);
    for (int i = 0; i < 10; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.35f, 2.5f);
        dm_gov_tick_250ms(&s);
        if (dm_gov_is_precooling()) {
            assert(dm_gov_is_cold_sleeping() == 0);
        }
    }

    // 7. Cool light steady state still enters 0 Hz cold sleep cleanly at tick 8.
    dm_gov_reset_state();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.30f, 2.5f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_cold_sleeping() == 1);
    assert(dm_gov_is_active() == 0);

    // 8. Low-RAM memory_mb clears burst bits without disturbing other ah_cadence bits.
    dm_gov_reset_state();
    atomic_store(&dm_gov_ctrl_line_.ah_cadence, 4u | NX_GOV_AHC_BURST_ALLOW | NX_GOV_AHC_BURST_BOOST);
    dm_gov_note_memory_mb(1500u, 3200u);
    dm_gov_note_memory_mb(1500u, 3200u);
    assert(atomic_load(&dm_gov_ctrl_line_.ah_cadence) == 4u);

    puts("PASS: test_pillars_bowser_ane C harness");
    return 0;
}
"""


FG_PICK_HARNESS = r"""
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>

static _Atomic int g_fg_ane_busy[2];
static _Atomic int g_fg_ane_ready_slot = -1;
static int g_fg_ane_next_slot;
static _Atomic uint64_t g_fg_ane_seq, g_fg_ane_cut_seq, g_fg_ane_slot_seq[2], g_fg_ane_used_seq;

__FG_PICK_CODE__

int main(void) {
    // Still frame must neither consume nor pack/dispatch ANE inference.
    fg_ane_pick_t st = fg_ane_pick_slots(0, 1);
    assert(st.use_slot == -1 && st.pack_slot == -1);

    // Scene cut must neither consume pre-cut flow nor pack cross-cut pair.
    fg_ane_pick_t ct = fg_ane_pick_slots(1, 0);
    assert(ct.use_slot == -1 && ct.pack_slot == -1);

    // Next moving frame packs cleanly, then hits on frame N+1.
    fg_ane_pick_t p0 = fg_ane_pick_slots(0, 0);
    assert(p0.use_slot == -1 && p0.pack_slot == 0);
    atomic_store(&g_fg_ane_slot_seq[0], p0.pack_seq);
    atomic_store(&g_fg_ane_ready_slot, 0);

    fg_ane_pick_t p1 = fg_ane_pick_slots(0, 0);
    assert(p1.use_slot == 0 && p1.pack_slot == 1);

    // Still frame right after active motion suppresses both use and pack.
    atomic_store(&g_fg_ane_slot_seq[1], p1.pack_seq);
    atomic_store(&g_fg_ane_ready_slot, 1);
    fg_ane_pick_t p2 = fg_ane_pick_slots(0, 1);
    assert(p2.use_slot == -1 && p2.pack_slot == -1);

    // fg_ane_note_cut invalidates ready slot cleanly.
    fg_ane_note_cut();
    fg_ane_pick_t p3 = fg_ane_pick_slots(0, 0);
    assert(p3.use_slot == -1 && p3.pack_slot >= 0);

    puts("PASS: fg_ane_pick_slots still/cut suppression");
    return 0;
}
"""


class TestPillarsBowserAneStatic(unittest.TestCase):
    def test_pure_lf_and_no_dm_env_literals(self) -> None:
        owned = [DM_GOV_H, HLE_GOV_C, HGOV_M, ANE_M, ANE_H, FG_INC, AH_INC, NDVE_INC, TEX_ANE_INC]
        for p in owned:
            self.assertNotIn(b"\r", p.read_bytes(), f"CRLF found in {p}")
        for p in (DM_GOV_H, HLE_GOV_C, HGOV_M, ANE_M, ANE_H):
            text = p.read_text(encoding="utf-8")
            self.assertIsNone(re.search(r'"DM_[A-Z0-9_]*"', text), f"forbidden DM_* literal in {p}")

    def test_structural_optimizations_present(self) -> None:
        hgov = HGOV_M.read_text(encoding="utf-8")
        poll_idx = hgov.index("int nvn_hyper_gov_ane_poll(")
        poll_body = hgov[poll_idx : poll_idx + 900]
        self.assertLess(
            poll_body.index("done_submit_id"),
            poll_body.index("clock_gettime_nsec_np"),
            "nvn_hyper_gov_ane_poll must short-circuit before clock_gettime_nsec_np",
        )

        ane = ANE_M.read_text(encoding="utf-8")
        self.assertIn("int in_packed;", ane)
        self.assertIn("cached->feat = feat_p;", ane)
        self.assertIn("cached->in_packed = 1;", ane)
        self.assertIn("cached->feat = nil;\n                cached->in_packed = 0;\n                free(cached->in_bounce);", ane)

        fg = FG_INC.read_text(encoding="utf-8")
        self.assertIn("if (ane_avail && !cut_now && !prev_still) {", fg)
        self.assertIn("if (cut_now || prev_still) {\n        return out;\n    }", fg)

        tex_ane = TEX_ANE_INC.read_text(encoding="utf-8")
        self.assertIn("NSHashTable<id<MTLTexture>> *seen =", tex_ane)
        self.assertNotIn("[evict containsObject:tx]", tex_ane)


@unittest.skipUnless(sys.platform == "darwin", "Darwin clang/sanitizer test")
class TestPillarsBowserAneRuntime(unittest.TestCase):
    def _compile_and_run(self, src_text: str, extra_sources: list[Path], flags: list[str], name: str) -> None:
        cc = _xcode_clang_cmd()
        with tempfile.TemporaryDirectory(prefix=f"pillars_ba_{name}_") as td:
            c_path = Path(td) / f"{name}.c"
            bin_path = Path(td) / name
            c_path.write_text(src_text, encoding="utf-8")
            cmd = [
                *cc,
                "-std=gnu11",
                "-Wall",
                "-Wextra",
                "-Werror",
                f"-I{HOST_DIR}",
                *flags,
                str(c_path),
                *[str(p) for p in extra_sources],
                "-lm",
                "-lpthread",
                "-o",
                str(bin_path),
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"compile failed:\n{comp.stderr}")
            run = subprocess.run([str(bin_path)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, f"runtime failed:\n{run.stdout}\n{run.stderr}")

    def test_bowser_pillars_o2_and_asan(self) -> None:
        self._compile_and_run(C_HARNESS, [HLE_GOV_C], ["-O2"], "gov_o2")
        self._compile_and_run(
            C_HARNESS,
            [HLE_GOV_C],
            ["-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"],
            "gov_asan",
        )

    def test_fg_ane_pick_slots_still_cut_o2_and_asan(self) -> None:
        fg_src = FG_INC.read_text(encoding="utf-8")
        m = re.search(
            r"(typedef struct \{\s*int use_slot;.*?static fg_ane_pick_t fg_ane_pick_slots\(int cut_now, int prev_still\) \{.*?\n\})",
            fg_src,
            re.S,
        )
        assert m is not None
        src = FG_PICK_HARNESS.replace("__FG_PICK_CODE__", m.group(1))
        self._compile_and_run(src, [], ["-O2"], "fg_pick_o2")
        self._compile_and_run(
            src,
            [],
            ["-O1", "-g", "-fsanitize=address,undefined", "-fno-omit-frame-pointer"],
            "fg_pick_asan",
        )


if __name__ == "__main__":
    unittest.main()
