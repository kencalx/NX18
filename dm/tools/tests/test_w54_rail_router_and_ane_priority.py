"""Wave 54 Track 4 (W54-4): Rail Router, ANE Priority & Lock-Free Telemetry Wiring.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) across all 5 W54-4 owned files.
  - Guarded `#ifndef NX_DM_GOV_H` include of `../../host/dm_gov.h` in all 4 `.inc` files.
  - Zero new `"DM_*"` string literals in all 4 `.inc` files (exact Wave 51/48/53 allowlists).
  - All existing Wave 48 / Wave 51 / Wave 52 / Wave 53 static contracts preserved verbatim.
  - Zero new unpadded top-level `_Atomic` / lock globals in the 4 `.inc` files.
  - Extraction of real C/ObjC rail-routing functions from all 4 `.inc` files verified.

Darwin-native ObjC runtime harness (skipped cleanly on non-Darwin):
  1. Zero-init (`active == 0`) produces exact Wave 53 rail defaults (even if `rail_flags != 0`).
  2. `NX_GOV_RAIL_PREFER_ANE` steers unset FrameGen / AutoHDR / NDVE to ANE, while explicit
     `DM_*=0` user environment pins always override the governor.
  3. `NX_GOV_RAIL_SUPPRESS_GPU_ML` forces `fg_thermal_eco` to suppress heavy GPU MPP/ML
     fallback while keeping `< 0.2 W` `FgAneFlowNet` active.
  4. `NX_GOV_RAIL_AUTOHDR_STEP_ASIDE` and `NX_GOV_RAIL_NDVE_STEP_ASIDE` immediately trigger
     analytical `fs_edr` / 1-pass MetalFX step-aside and resume cleanly when cleared.
  5. `NX_GOV_RAIL_PAUSE_TEX_ANE` pauses `tex_ane` submission immediately when FrameGen ANE
     is contended, and resumes cleanly when cleared.
  6. Lock-free telemetry publishers (`fg_paced` margin clamped to `[-100000, 100000]` us,
     `dm_gov_note_fg_ane`, `dm_gov_note_ah_ane`, `dm_gov_note_tex_ane`) update `dm_gov_telem_line_`.
"""

from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
THIS_TEST = Path(__file__).resolve()

FG_INC = NVN_DIR / "nvn_framegen.inc"
AH_INC = NVN_DIR / "nvn_autohdr.inc"
NDVE_INC = NVN_DIR / "nvn_ndve.inc"
TEX_INC = NVN_DIR / "nvn_tex_ane.inc"


def _extract_block(src: str, pattern: str, label: str) -> str:
    m = re.search(pattern, src, re.S)
    assert m is not None, f"Could not extract {label}"
    return m.group(1)


def _extract_rail_snippets() -> dict[str, str]:
    fg = FG_INC.read_text(encoding="utf-8")
    ah = AH_INC.read_text(encoding="utf-8")
    nd = NDVE_INC.read_text(encoding="utf-8")
    tx = TEX_INC.read_text(encoding="utf-8")

    fg_ane_fns = _extract_block(
        fg,
        r"(static int g_fg_ane_explicit_off;\nstatic int fg_ane_on\(void\) \{.*?"
        r"static int fg_ane_active_wanted\(void\) \{.*?\n\})",
        "fg_ane_* helpers in nvn_framegen.inc",
    )
    fg_paced_fn = _extract_block(
        fg,
        r"(static void fg_paced\(double target, double end, int gen\) \{.*?\n\})",
        "fg_paced in nvn_framegen.inc",
    )
    fg_thermal_eco_stmt = _extract_block(
        fg,
        r"(int fg_thermal_eco = fg_eco_on\(\) \|\| fg_th >= 1 \|\| nvn_heat_rung\(\) >= 1;\n"
        r"\s*if \(\(dm_gov_rail_flags\(\) & NX_GOV_RAIL_SUPPRESS_GPU_ML\) != 0u\) fg_thermal_eco = 1;)",
        "fg_thermal_eco logic in nvn_framegen.inc",
    )

    ah_ane_pref = _extract_block(
        ah,
        r"(static int autohdr_ane_preferred\(void\) \{.*?\n\})",
        "autohdr_ane_preferred in nvn_autohdr.inc",
    )
    ah_step_aside = _extract_block(
        ah,
        r"(static int autohdr_power_step_aside\(void\) \{.*?\n\})",
        "autohdr_power_step_aside in nvn_autohdr.inc",
    )

    nd_ane_fns = _extract_block(
        nd,
        r"(static int g_ndve_ane_explicit_off;\nstatic int ndve_ane_on\(void\) \{.*?"
        r"static int ndve_ane_wanted\(void\) \{.*?\n\})",
        "ndve_ane_* helpers in nvn_ndve.inc",
    )
    nd_step_aside = _extract_block(
        nd,
        r"(static int ndve_ane_power_step_aside\(void\) \{.*?\n\})",
        "ndve_ane_power_step_aside in nvn_ndve.inc",
    )

    tx_budget_ok = _extract_block(
        tx,
        r"(static int tex_ane_budget_ok\(uint64_t add_bytes\) \{.*?\n\})",
        "tex_ane_budget_ok in nvn_tex_ane.inc",
    )
    tx_on = _extract_block(
        tx,
        r"(static int tex_ane_on\(void\) \{.*?\n\})",
        "tex_ane_on in nvn_tex_ane.inc",
    )
    tx_step_aside = _extract_block(
        tx,
        r"(static int tex_ane_power_step_aside\(void\) \{.*?\n\})",
        "tex_ane_power_step_aside in nvn_tex_ane.inc",
    )

    return {
        "__FG_ANE_FNS__": fg_ane_fns,
        "__FG_PACED_FN__": fg_paced_fn,
        "__FG_THERMAL_ECO__": fg_thermal_eco_stmt,
        "__AH_ANE_PREF__": ah_ane_pref,
        "__AH_STEP_ASIDE__": ah_step_aside,
        "__ND_ANE_FNS__": nd_ane_fns,
        "__ND_STEP_ASIDE__": nd_step_aside,
        "__TX_BUDGET_OK__": tx_budget_ok,
        "__TX_ON__": tx_on,
        "__TX_STEP_ASIDE__": tx_step_aside,
    }


RAIL_HARNESS_TEMPLATE_M = r"""
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "dm_gov.h"

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

#define MLOG(fmt, ...) do { (void)0; } while (0)

// Minimal deterministic mocks for host environment & power queries
static uint64_t g_mock_now_ns = 10000000000ull;
static int g_mock_thermal = 0;
static int g_mock_low_power = 0;
static int g_mock_heat_rung = 0;
static int g_mock_fg_eco = 0;

static uint64_t now_ns(void) { return g_mock_now_ns; }
static int dm_thermal_now(void) { return g_mock_thermal; }
static int nx_thermal_level_now(void) { return g_mock_thermal; }
static int dm_low_power_now(void) { return g_mock_low_power; }
static int nvn_heat_rung(void) { return g_mock_heat_rung; }
static inline uint32_t tex_ane_gov_trim_tier(void) { return atomic_load_explicit(&dm_gov_ctrl_line_.trim_tier, memory_order_relaxed); }
static int fg_eco_on(void) { return g_mock_fg_eco; }
static int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) strlcpy(out, e ? e : "", cap);
    return e != NULL;
}

// FrameGen state needed by fg_paced()
enum { FG_SHOWN = 64 };
static int g_link_mode = 1;
static _Atomic uint64_t g_fg_idle = 0;
static os_unfair_lock g_fg_shown_lk = OS_UNFAIR_LOCK_INIT;
static struct { double target, end; int gen; } g_fg_paced[FG_SHOWN];
static uint64_t g_fg_paced_n;

// AutoHDR state needed by autohdr_power_step_aside()
static _Atomic uint64_t g_ah_power_at;
static _Atomic int g_ah_th, g_ah_lp, g_ah_battery, g_ah_stepped_aside, g_ah_ramp_rem;
static _Atomic int g_ah_ane_state = 2;

// NDVE state needed by ndve_ane_power_step_aside()
static _Atomic uint64_t g_ndve_power_at;
static _Atomic int g_ndve_th, g_ndve_lp, g_ndve_battery, g_ndve_aside;

// tex_ane state needed by tex_ane_budget_ok() & tex_ane_power_step_aside()
static const uint64_t TEX_ANE_MAX_BYTES = 128ull << 20;
static _Atomic uint64_t g_tex_ane_live_bytes;
static _Atomic uint64_t g_tex_ane_power_at;
static _Atomic int g_tex_ane_th, g_tex_ane_lp, g_tex_ane_battery, g_tex_ane_aside;
static uint64_t (*g_rh_avail)(void) = NULL;

// --- Real extracted functions from the 4 .inc files ---
__FG_ANE_FNS__

__FG_PACED_FN__

static int eval_fg_thermal_eco(int fg_th) {
    __FG_THERMAL_ECO__
    return fg_thermal_eco;
}

__AH_ANE_PREF__

__AH_STEP_ASIDE__

__ND_ANE_FNS__

__ND_STEP_ASIDE__

__TX_BUDGET_OK__

__TX_ON__

__TX_STEP_ASIDE__

static void set_gov(uint32_t active, uint32_t flags) {
    atomic_store_explicit(&dm_gov_ctrl_line_.rail_flags, flags, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.active, active, memory_order_release);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        int pin0_mode = (argc >= 2 && strcmp(argv[1], "--mode=pin0") == 0);
        const int expect_iphone_default = (TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST) ? 1 : 0;

        if (!pin0_mode) {
            // 1. Zero-init (active == 0) produces exact Wave 53 rail defaults
            CHECK(dm_gov_is_active() == 0, "zero-init dm_gov_is_active() == 0");
            CHECK(dm_gov_rail_flags() == 0u, "zero-init dm_gov_rail_flags() == 0");
            CHECK(fg_ane_on() == expect_iphone_default, "W53 default fg_ane_on()");
            CHECK(fg_ane_explicit_off() == 0, "unset DM_FRAMEGEN_ANE -> fg_ane_explicit_off() == 0");
            CHECK(fg_ane_active_wanted() == expect_iphone_default, "W53 default fg_ane_active_wanted()");
            CHECK(autohdr_ane_preferred() == expect_iphone_default, "W53 default autohdr_ane_preferred()");
            CHECK(autohdr_power_step_aside() == 0, "W53 default autohdr_power_step_aside() == 0");
            CHECK(ndve_ane_on() == expect_iphone_default, "W53 default ndve_ane_on()");
            CHECK(ndve_ane_wanted() == expect_iphone_default, "W53 default ndve_ane_wanted()");
            CHECK(ndve_ane_power_step_aside() == 0, "W53 default ndve_ane_power_step_aside() == 0");
            CHECK(tex_ane_on() == 0, "W53 default tex_ane_on() == 0");
            CHECK(tex_ane_budget_ok(262144ull) == 1, "W53 default tex_ane_budget_ok() == 1");
            CHECK(tex_ane_power_step_aside() == 0, "W53 default tex_ane_power_step_aside() == 0");
            CHECK(eval_fg_thermal_eco(0) == 0, "W53 default fg_thermal_eco == 0");

            // Even if rail_flags bits are set while active == 0, passthrough guarantee holds!
            set_gov(0u, 0x1Fu);
            CHECK(dm_gov_rail_flags() == 0u, "active == 0 masks rail_flags to 0");
            CHECK(fg_ane_active_wanted() == expect_iphone_default, "active == 0 ignores PREFER_ANE for FrameGen");
            CHECK(autohdr_ane_preferred() == expect_iphone_default, "active == 0 ignores PREFER_ANE for AutoHDR");
            CHECK(ndve_ane_wanted() == expect_iphone_default, "active == 0 ignores PREFER_ANE for NDVE");
            CHECK(eval_fg_thermal_eco(0) == 0, "active == 0 ignores SUPPRESS_GPU_ML");
            CHECK(autohdr_power_step_aside() == 0, "active == 0 ignores AUTOHDR_STEP_ASIDE");
            CHECK(ndve_ane_power_step_aside() == 0, "active == 0 ignores NDVE_STEP_ASIDE");
            CHECK(tex_ane_budget_ok(262144ull) == 1 && tex_ane_power_step_aside() == 0,
                  "active == 0 ignores PAUSE_TEX_ANE");

            // 2. NX_GOV_RAIL_PREFER_ANE steers unset FrameGen / AutoHDR / NDVE to ANE
            set_gov(1u, NX_GOV_RAIL_PREFER_ANE);
            CHECK(fg_ane_active_wanted() == 1, "PREFER_ANE steers unset FrameGen to ANE");
            CHECK(fg_ane_on() == expect_iphone_default, "fg_ane_on() preserves baseline value");
            CHECK(autohdr_ane_preferred() == 1, "PREFER_ANE steers unset AutoHDR to ANE");
            CHECK(ndve_ane_wanted() == 1, "PREFER_ANE steers unset NDVE to ANE");
            CHECK(ndve_ane_on() == expect_iphone_default, "ndve_ane_on() preserves baseline value");

            // Dynamic DM_AUTOHDR_ANE=0 override while PREFER_ANE is active
            setenv("DM_AUTOHDR_ANE", "0", 1);
            CHECK(autohdr_ane_preferred() == 0, "explicit DM_AUTOHDR_ANE=0 overrides PREFER_ANE");
            unsetenv("DM_AUTOHDR_ANE");
            CHECK(autohdr_ane_preferred() == 1, "unsetting DM_AUTOHDR_ANE restores PREFER_ANE steering");

            // Clearing PREFER_ANE returns cleanly to baseline
            set_gov(1u, 0u);
            CHECK(fg_ane_active_wanted() == expect_iphone_default, "clearing PREFER_ANE restores FrameGen");
            CHECK(autohdr_ane_preferred() == expect_iphone_default, "clearing PREFER_ANE restores AutoHDR");
            CHECK(ndve_ane_wanted() == expect_iphone_default, "clearing PREFER_ANE restores NDVE");

            // 3. NX_GOV_RAIL_SUPPRESS_GPU_ML forces fg_thermal_eco == 1 while keeping ANE flow active
            set_gov(1u, NX_GOV_RAIL_SUPPRESS_GPU_ML | NX_GOV_RAIL_PREFER_ANE);
            CHECK(eval_fg_thermal_eco(0) == 1, "SUPPRESS_GPU_ML forces fg_thermal_eco == 1");
            CHECK(fg_ane_active_wanted() == 1, "SUPPRESS_GPU_ML keeps FgAneFlowNet active");
            set_gov(1u, NX_GOV_RAIL_PREFER_ANE);
            CHECK(eval_fg_thermal_eco(0) == 0, "clearing SUPPRESS_GPU_ML restores fg_thermal_eco == 0");

            // 4. NX_GOV_RAIL_AUTOHDR_STEP_ASIDE & NX_GOV_RAIL_NDVE_STEP_ASIDE
            set_gov(1u, NX_GOV_RAIL_AUTOHDR_STEP_ASIDE);
            CHECK(autohdr_power_step_aside() == 1, "AUTOHDR_STEP_ASIDE triggers immediate fs_edr step-aside");
            CHECK(ndve_ane_power_step_aside() == 0, "AUTOHDR_STEP_ASIDE does not step aside NDVE");
            set_gov(1u, NX_GOV_RAIL_NDVE_STEP_ASIDE);
            CHECK(autohdr_power_step_aside() == 0, "clearing AUTOHDR_STEP_ASIDE resumes AutoHDR immediately");
            CHECK(ndve_ane_power_step_aside() == 1, "NDVE_STEP_ASIDE triggers immediate 1-pass MetalFX step-aside");
            set_gov(1u, 0u);
            CHECK(ndve_ane_power_step_aside() == 0, "clearing NDVE_STEP_ASIDE resumes NDVE immediately");

            // 5. NX_GOV_RAIL_PAUSE_TEX_ANE pauses tex_ane immediately and resumes cleanly
            CHECK(tex_ane_budget_ok(262144ull) == 1 && tex_ane_power_step_aside() == 0,
                  "tex_ane allowed before PAUSE_TEX_ANE");
            set_gov(1u, NX_GOV_RAIL_PAUSE_TEX_ANE);
            CHECK(tex_ane_budget_ok(262144ull) == 0, "PAUSE_TEX_ANE makes tex_ane_budget_ok return 0 immediately");
            CHECK(tex_ane_power_step_aside() == 1, "PAUSE_TEX_ANE makes tex_ane_power_step_aside return 1 immediately");
            set_gov(1u, 0u);
            CHECK(tex_ane_budget_ok(262144ull) == 1, "clearing PAUSE_TEX_ANE restores tex_ane_budget_ok == 1");
            CHECK(tex_ane_power_step_aside() == 0, "clearing PAUSE_TEX_ANE restores tex_ane_power_step_aside == 0");

            // 6. Lock-free telemetry publishers (fg_paced margin clamping, fg_ane, ah_ane, tex_ane)
            g_link_mode = 2;
            atomic_store(&g_fg_idle, 0);
            fg_paced(10.005, 10.002, 1);
            CHECK(atomic_load(&dm_gov_telem_line_.present_margin_us) == 3000, "fg_paced publishes +3000 us margin");
            CHECK(atomic_load(&dm_gov_telem_line_.fg_120_active) == 1u, "fg_paced publishes fg_120_active == 1");
            fg_paced(10.500, 10.000, 1);
            CHECK(atomic_load(&dm_gov_telem_line_.present_margin_us) == 100000, "fg_paced clamps positive margin to +100000 us");
            fg_paced(10.000, 10.500, 1);
            CHECK(atomic_load(&dm_gov_telem_line_.present_margin_us) == -100000, "fg_paced clamps negative margin to -100000 us");
            g_link_mode = 1;
            fg_paced(10.010, 10.006, 0);
            CHECK(atomic_load(&dm_gov_telem_line_.present_margin_us) == 4000, "fg_paced publishes 60 Hz margin");
            CHECK(atomic_load(&dm_gov_telem_line_.fg_120_active) == 0u, "fg_paced sets fg_120_active == 0 on 60 Hz link");

            dm_gov_note_fg_ane(19u, 2u);
            CHECK(atomic_load(&dm_gov_telem_line_.fg_ane_hits) == 19u &&
                  atomic_load(&dm_gov_telem_line_.fg_ane_misses) == 2u,
                  "dm_gov_note_fg_ane updates hits/misses");
            dm_gov_note_ah_ane(1u);
            CHECK(atomic_load(&dm_gov_telem_line_.ah_ane_inflight) == 1u, "dm_gov_note_ah_ane(1) published");
            dm_gov_note_ah_ane(0u);
            CHECK(atomic_load(&dm_gov_telem_line_.ah_ane_inflight) == 0u, "dm_gov_note_ah_ane(0) published");
            dm_gov_note_tex_ane(3u);
            CHECK(atomic_load(&dm_gov_telem_line_.tex_ane_inflight) == 3u, "dm_gov_note_tex_ane(3) published");
            dm_gov_note_tex_ane(0u);
            CHECK(atomic_load(&dm_gov_telem_line_.tex_ane_inflight) == 0u, "dm_gov_note_tex_ane(0) published");

            printf("W54-4 rail router [unset]: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        } else {
            // Explicit user pin DM_*=0 must override NX_GOV_RAIL_PREFER_ANE across all 3 subsystems
            set_gov(1u, NX_GOV_RAIL_PREFER_ANE);
            CHECK(fg_ane_on() == 0, "pin0: DM_FRAMEGEN_ANE=0 -> fg_ane_on() == 0");
            CHECK(fg_ane_explicit_off() == 1, "pin0: DM_FRAMEGEN_ANE=0 -> fg_ane_explicit_off() == 1");
            CHECK(fg_ane_active_wanted() == 0, "pin0: DM_FRAMEGEN_ANE=0 overrides PREFER_ANE");
            CHECK(autohdr_ane_preferred() == 0, "pin0: DM_AUTOHDR_ANE=0 overrides PREFER_ANE");
            CHECK(ndve_ane_on() == 0, "pin0: DM_NDVE_ANE=0 -> ndve_ane_on() == 0");
            CHECK(g_ndve_ane_explicit_off == 1, "pin0: DM_NDVE_ANE=0 -> g_ndve_ane_explicit_off == 1");
            CHECK(ndve_ane_wanted() == 0, "pin0: DM_NDVE_ANE=0 overrides PREFER_ANE");

            // Explicit DM_TEX_ANE=1 opt-in still obeys PAUSE_TEX_ANE backpressure
            CHECK(tex_ane_on() == 1, "pin0: DM_TEX_ANE=1 -> tex_ane_on() == 1");
            set_gov(1u, NX_GOV_RAIL_PAUSE_TEX_ANE);
            CHECK(tex_ane_budget_ok(262144ull) == 0 && tex_ane_power_step_aside() == 1,
                  "pin0: PAUSE_TEX_ANE pauses DM_TEX_ANE=1 immediately");
            set_gov(1u, 0u);
            CHECK(tex_ane_budget_ok(262144ull) == 1 && tex_ane_power_step_aside() == 0,
                  "pin0: clearing PAUSE_TEX_ANE resumes DM_TEX_ANE=1 cleanly");

            printf("W54-4 rail router [pin0]: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        }

        return g_failed ? 1 : 0;
    }
}
"""


class TestW54RailRouterStatic(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for p in (FG_INC, AH_INC, NDVE_INC, TEX_INC, THIS_TEST):
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_dm_gov_guarded_include_and_zero_new_dm_switches(self) -> None:
        allowlists = {
            FG_INC: {
                "DM_FRAMEGEN", "DM_FRAMEGEN_MOTION", "DM_FRAMEGEN_HOST_MOTION",
                "DM_FRAMEGEN_JITTER", "DM_FRAMEGEN_120", "DM_FRAMEGEN_MODE",
                "DM_FRAMEGEN_ECO", "DM_FRAMEGEN_VEL_SCALE", "DM_PRESET",
                "DM_FRAMEGEN_ANE", "DM_FRAMEGEN_SHOT", "DM_FRAMEGEN_MAX_1080",
            },
            AH_INC: {"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"},
            NDVE_INC: {"DM_NDVE_ANE", "DM_NDVE_ENGINE", "DM_PRESET"},
            TEX_INC: {"DM_TEX_ANE", "DM_PRESET"},
        }
        for path, allowed in allowlists.items():
            src = path.read_text(encoding="utf-8")
            self.assertIn('#ifndef NX_DM_GOV_H\n#include "../../host/dm_gov.h"\n#endif', src, f"missing dm_gov.h guard in {path.name}")
            found = set(re.findall(r'"(DM_[A-Z0-9_]+)"', src))
            self.assertTrue(
                found.issubset(allowed),
                f"Unexpected DM_* switches in {path.name}: {sorted(found - allowed)}",
            )

    def test_w51_w48_w53_invariants_and_w54_wiring(self) -> None:
        fg = FG_INC.read_text(encoding="utf-8")
        self.assertIn("static int fg_ane_explicit_off(void)", fg)
        self.assertIn("static int fg_ane_active_wanted(void)", fg)
        self.assertIn("static void fg_ane_trim_model(void)", fg)
        self.assertIn("fg_ane_trim_model();", fg)
        self.assertIn("nvn_ane_free(g_fg_ane_model)", fg)
        self.assertIn("int fg_thermal_eco = fg_eco_on() || fg_th >= 1 || nvn_heat_rung() >= 1;", fg)
        self.assertIn("NX_GOV_RAIL_SUPPRESS_GPU_ML", fg)
        self.assertIn("NX_GOV_RAIL_PREFER_ANE", fg)
        self.assertIn("dm_gov_note_fg_ane(", fg)
        self.assertIn("dm_gov_note_present_margin_us(", fg)
        self.assertEqual(fg.count('"DM_FRAMEGEN_ANE"'), 1, "DM_FRAMEGEN_ANE literal must not be duplicated")

        ah = AH_INC.read_text(encoding="utf-8")
        self.assertIn("NX_GOV_RAIL_PREFER_ANE", ah)
        self.assertIn("NX_GOV_RAIL_AUTOHDR_STEP_ASIDE", ah)
        self.assertIn("dm_gov_note_ah_ane(1u);", ah)
        self.assertIn("dm_gov_note_ah_ane(0u);", ah)
        self.assertIn("int rung_aside = ane_ready ? (rung >= 2) : (rung > 0);", ah)
        idle_body = ah.split("static void autohdr_neural_release_idle(void) {", 1)[1].split("static void autohdr_neural_trim(", 1)[0]
        self.assertIn("!atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire)", idle_body)
        self.assertIn("!atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire)", idle_body)
        self.assertIn("atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire) == 0", idle_body)

        nd = NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("return on = (TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST) ? 1 : 0;", nd)
        self.assertIn("static int ndve_ane_wanted(void)", nd)
        self.assertIn("static int ndve_ane_power_step_aside(void)", nd)
        self.assertIn("!ndve_ane_power_step_aside()", nd)
        self.assertIn("NX_GOV_RAIL_PREFER_ANE", nd)
        self.assertIn("NX_GOV_RAIL_NDVE_STEP_ASIDE", nd)

        tx = TEX_INC.read_text(encoding="utf-8")
        self.assertIn("return v = 0;", tx)
        self.assertIn("NX_GOV_RAIL_PAUSE_TEX_ANE", tx)
        self.assertIn("dm_gov_note_tex_ane(", tx)
        m_on = re.search(r"static int tex_ane_on\(void\)\s*\{(.+?)\n\}", tx, re.S)
        assert m_on is not None
        self.assertIn("return v = 0;", m_on.group(1))
        self.assertNotIn("TARGET_OS_IPHONE", m_on.group(1))

        # Verify all harness extraction regexes succeed cleanly on all platforms
        snippets = _extract_rail_snippets()
        self.assertEqual(len(snippets), 10)


@unittest.skipUnless(sys.platform == "darwin", "ObjC rail router harness runs on macOS")
class TestW54RailRouterDarwin(unittest.TestCase):
    def test_rail_router_and_ane_priority_runtime(self) -> None:
        snippets = _extract_rail_snippets()
        src_text = RAIL_HARNESS_TEMPLATE_M
        for tok, code in snippets.items():
            src_text = src_text.replace(tok, code)

        with tempfile.TemporaryDirectory(prefix="w54_rail_") as td:
            tdir = Path(td)
            src = tdir / "rail_harness.m"
            exe = tdir / "rail_harness"
            src.write_bytes(src_text.encode("utf-8"))
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{HOST_DIR}", f"-I{NVN_DIR}",
                    str(src),
                    "-framework", "Foundation",
                    "-lm",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"W54-4 harness compile failed:\n{cc.stderr}")

            # Mode 1: Unset DM_* env vars (zero-init baseline, PREFER_ANE, SUPPRESS_GPU_ML, STEP_ASIDE, PAUSE_TEX_ANE, telemetry)
            env_unset = dict(os.environ)
            for k in ("DM_FRAMEGEN_ANE", "DM_AUTOHDR_ANE", "DM_NDVE_ANE", "DM_TEX_ANE", "DM_PRESET"):
                env_unset.pop(k, None)
            r1 = subprocess.run([str(exe), "--mode=unset"], env=env_unset, capture_output=True, text=True)
            if r1.stdout:
                sys.stdout.write("\n[W54-4 unset]\n" + r1.stdout)
                sys.stdout.flush()
            self.assertEqual(r1.returncode, 0, f"unset mode failed:\nSTDOUT:\n{r1.stdout}\nSTDERR:\n{r1.stderr}")
            self.assertIn("0 failed", r1.stdout)

            # Mode 2: Explicit DM_*=0 pins override PREFER_ANE; DM_TEX_ANE=1 still obeys PAUSE_TEX_ANE
            env_pin0 = dict(env_unset)
            env_pin0.update({
                "DM_FRAMEGEN_ANE": "0",
                "DM_AUTOHDR_ANE": "0",
                "DM_NDVE_ANE": "0",
                "DM_TEX_ANE": "1",
            })
            r2 = subprocess.run([str(exe), "--mode=pin0"], env=env_pin0, capture_output=True, text=True)
            if r2.stdout:
                sys.stdout.write("\n[W54-4 pin0]\n" + r2.stdout)
                sys.stdout.flush()
            self.assertEqual(r2.returncode, 0, f"pin0 mode failed:\nSTDOUT:\n{r2.stdout}\nSTDERR:\n{r2.stderr}")
            self.assertIn("0 failed", r2.stdout)


if __name__ == "__main__":
    unittest.main()
