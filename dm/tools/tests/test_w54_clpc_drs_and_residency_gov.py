"""Wave 54 Track W54-3 verification suite:
  CLPC/DRS, 2-P-Core RT Budget, Poll/Record-Block Cap, and Proactive Memory Trim Governor Integration.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 5 W54-3 owned files.
  2. Zero new "DM_*" string literals added to the 4 C/ObjC owned files.
  3. Untouched aa_mpp_on() body (W51-3 contract) and frozen Ounce+ g_native_scale.
  4. Exact wiring invariants across nvn_rt.h, nvn_rec.h, nvn_mtl.m, and hle_nvn.c:
     - nvn_rtw_over_count() helper and preserved RT macros/inlines in nvn_rt.h.
     - dm_gov_poll_ns() and dm_gov_rec_free_cap(REC_FREE_CAP) in nvn_rec.h.
     - mtl_gov_request_trim() (mem_trim_on, 5 s atomic DM_LINE cooldown, pressure trim guard,
       trim_req_raise) and dm_gov_note_memory_mb() in nvn_mtl.m.
     - g_rt_budget_pinned + dm_gov_rt_budget_pct(), g_drs_target_pinned + dm_gov_drs_target_pm()
       (preserving g_drs.hold Battery Saver), gov_sample_publish() from both drs_gpu_tick() and
       nvn_heat_tick() 250 ms fallback, dm_gov_set_title_id(), and nvn_hyper_gov_trim() in
       dm_gfx_trim() in hle_nvn.c.
  5. Cross-platform Python closed-loop dynamical model check across all 5 A20 Pro scenarios.

Darwin native C checks (skipped cleanly on non-Darwin):
  1. Header integration test (-Wall -Wextra -Werror): dm_gov.h + nvn_rt.h + nvn_drs_gpu.h
     zero-init passthrough, cache-line sizes, nvn_rtw_over_count, and User Env-Pin Override.
  2. Closed-Loop Dynamical Trace-Replay Simulator linking real dm/host/hle_gov.c +
     nvn_drs_gpu.h + nvn_rt.h across 4 x 30-second (120 x 250 ms) A20 Pro workloads +
     Scenario 5 (User Env-Pin Override), comparing Wave 53 Baseline (active=0) vs
     Wave 54 Safety-Shielded Hyper-Governor (hle_gov.c active).
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
NVN = REPO / "dm" / "gfx" / "nvn"
THIS_TEST = Path(__file__).resolve()

HLE_NVN_C = NVN / "hle_nvn.c"
NVN_RT_H = NVN / "nvn_rt.h"
NVN_REC_H = NVN / "nvn_rec.h"
NVN_MTL_M = NVN / "nvn_mtl.m"
DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"

OWNED_FILES = (
    HLE_NVN_C,
    NVN_RT_H,
    NVN_REC_H,
    NVN_MTL_M,
    THIS_TEST,
)

C_OWNED_FILES = (
    HLE_NVN_C,
    NVN_RT_H,
    NVN_REC_H,
    NVN_MTL_M,
)


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


# --- Cross-platform Python mirror of dm_gov.h inline safety-shield actuator readers ---

def _py_spin_scale_ns(ns: int, th: int, active: int, spin_q8: int) -> int:
    if th >= 2 or ns == 0:
        return 0
    if not active:
        return ns if th <= 0 else (ns >> 2)
    cap_q8 = 64 if th == 1 else 256
    q8 = max(0, min(cap_q8, spin_q8))
    return (ns * q8) >> 8


def _py_rescue_ns(th: int, nominal_ns: int, hot_ns: int, active: int, rescue_ns: int) -> int:
    if th >= 2:
        return hot_ns
    if not active:
        return nominal_ns
    if rescue_ns < 900000 or rescue_ns > 4500000:
        return nominal_ns
    if th == 1 and rescue_ns < nominal_ns:
        return nominal_ns
    return rescue_ns


def _py_poll_ns(th: int, nominal_ns: int, active: int, poll_ns: int) -> int:
    if th >= 1:
        return 0
    if not active:
        return nominal_ns
    return max(0, min(3000, poll_ns))


def _py_rec_free_cap(nominal_cap: int, active: int, cap_val: int) -> int:
    if not active:
        return nominal_cap
    if cap_val < 16 or cap_val > nominal_cap:
        return nominal_cap
    return cap_val


def _py_rt_budget_pct(base_pct: int, pcores: int, env_pinned: int, th: int, active: int, delta: int) -> int:
    if env_pinned or base_pct <= 0 or pcores > 2 or not active:
        return base_pct
    d = max(-25, min(20, delta))
    pct = base_pct + d
    hi = 130 if th >= 2 else (145 if th == 1 else 165)
    return max(120, min(hi, pct))


def _py_drs_target_pm(base_pm: int, env_pinned: int, active: int, delta: int) -> int:
    if env_pinned or base_pm <= 0 or not active:
        return base_pm
    d = max(-130, min(70, delta))
    return max(620, min(820, base_pm + d))


def _py_rt_clamp_sum(period_ms: float, pct: int, want=(11.4, 12.6, 3.4)) -> float:
    budget = period_ms * pct / 100.0
    enc_cap = period_ms * 0.30
    enc = min(want[2], enc_cap)
    avail_mr = max(1.0, budget - enc)
    main_c = min(want[0], max(1.0, avail_mr * 0.48))
    rep_c = min(want[1], max(1.0, avail_mr - main_c))
    return main_c + rep_c + enc


HEADER_CONTRACT_C = r"""
#define NX_DM_GOV_STRONG 1
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "dm_gov.h"
#include "nvn_rt.h"
#include "nvn_drs_gpu.h"

int main(void) {
    assert(sizeof(dm_gov_ctrl_line_t) == 128);
    assert(sizeof(dm_gov_telem_line_t) == 128);

    // nvn_rtw_over_count helper checks
    nvn_rtw rtw;
    memset(&rtw, 0, sizeof rtw);
    assert(nvn_rtw_over_count(NULL) == 0);
    assert(nvn_rtw_over_count(&rtw) == 0);
    __atomic_fetch_add(&rtw.over, 7, __ATOMIC_RELAXED);
    assert(nvn_rtw_over_count(&rtw) == 7);

    // Zero-init passthrough guarantee (active == 0)
    memset(&dm_gov_ctrl_line_, 0, sizeof dm_gov_ctrl_line_);
    memset(&dm_gov_telem_line_, 0, sizeof dm_gov_telem_line_);
    assert(dm_gov_is_active() == 0);
    assert(dm_gov_spin_scale_ns(15000ull, 0) == 15000ull);
    assert(dm_gov_spin_scale_ns(15000ull, 1) == 3750ull);
    assert(dm_gov_spin_scale_ns(15000ull, 2) == 0ull);
    assert(dm_gov_rescue_ns(0, 1500000ull, 4000000ull) == 1500000ull);
    assert(dm_gov_rescue_ns(2, 1500000ull, 4000000ull) == 4000000ull);
    assert(dm_gov_poll_ns(0, 2000ull) == 2000ull);
    assert(dm_gov_poll_ns(1, 2000ull) == 0ull);
    assert(dm_gov_rec_free_cap(64) == 64);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);
    assert(dm_gov_drs_target_pm(750, 0) == 750);
    assert(dm_gov_rail_flags() == 0u);

    // Telemetry memory publish helper
    dm_gov_note_memory_mb(1920u, 4128u);
    assert(atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed) == 1920u);
    assert(atomic_load_explicit(&dm_gov_telem_line_.footprint_mb, memory_order_relaxed) == 4128u);

    // Scenario 5: User Env-Pin Override + >2 P-core passthrough
    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, -120, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, 20, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rec_free_cap, 16, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.poll_ns, 800, memory_order_relaxed);

    // env_pinned == 1 leaves DM_DRS_GPU_TARGET and DM_RT_BUDGET_PCT 100% untouched
    assert(dm_gov_drs_target_pm(750, 1) == 750);
    assert(dm_gov_drs_target_pm(820, 1) == 820);
    assert(dm_gov_rt_budget_pct(145, 2, 1, 0) == 145);
    assert(dm_gov_rt_budget_pct(145, 2, 1, 2) == 145);
    assert(dm_gov_rt_budget_pct(160, 2, 1, 0) == 160);

    // env_pinned == 0 applies bounded deltas on <=2 P-cores
    assert(dm_gov_drs_target_pm(750, 0) == 630);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 165);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 1) == 145);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 2) == 130);
    // >2 P-cores (e.g. M4 Max 12 P-cores) stays untouched
    assert(dm_gov_rt_budget_pct(145, 12, 0, 0) == 145);
    // poll_ns & rec_free_cap active checks
    assert(dm_gov_poll_ns(0, 2000ull) == 800ull);
    assert(dm_gov_poll_ns(1, 2000ull) == 0ull);
    assert(dm_gov_rec_free_cap(64) == 16);

    // Verify nvn_drs_gpu_window respects updated target_pm
    nvn_drs_gpu drs;
    nvn_drs_gpu_init(&drs, 75);
    drs.target_pm = dm_gov_drs_target_pm(750, 0);
    assert(drs.target_pm == 630);

    printf("W54_HEADER_CONTRACT PASS\n");
    return 0;
}
"""


CLOSED_LOOP_SIM_C = r"""
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dm_gov.h"
#include "nvn_rt.h"
#include "nvn_drs_gpu.h"

// Mock mtl_gov_request_trim with 5-second simulated cooldown matching nvn_mtl.m
static uint64_t g_sim_now_ns = 0;
static uint64_t g_sim_trim_last_ns = 0;
static int g_sim_trim_calls = 0;
static int g_sim_trim_max_tier = 0;
static int g_sim_trim_pending_tier = 0;

void mtl_gov_request_trim(int tier) {
    if (tier <= 0) return;
    if (g_sim_trim_last_ns && g_sim_now_ns >= g_sim_trim_last_ns &&
        g_sim_now_ns - g_sim_trim_last_ns < 5000000000ull) {
        return;
    }
    g_sim_trim_last_ns = g_sim_now_ns;
    g_sim_trim_calls++;
    if (tier > g_sim_trim_max_tier) g_sim_trim_max_tier = tier;
    g_sim_trim_pending_tier = tier;
}

static void sim_reset(int active_gov) {
    g_sim_now_ns = 10000000000ull;
    g_sim_trim_last_ns = 0;
    g_sim_trim_calls = 0;
    g_sim_trim_max_tier = 0;
    g_sim_trim_pending_tier = 0;
    if (dm_gov_reset_state) dm_gov_reset_state();
    memset(&dm_gov_ctrl_line_, 0, sizeof dm_gov_ctrl_line_);
    memset(&dm_gov_telem_line_, 0, sizeof dm_gov_telem_line_);
    if (active_gov && dm_gov_set_title_id) {
        dm_gov_set_title_id(0x01007EF00011E000ull);
    }
}

static double drs_scale_of(int level) {
    if (level <= 0) return 1.0;
    if (level > 5) level = 5;
    return 1.0 - 0.1 * (double)level;
}

// ---------- Scenario 1: Thermal Power-Ramp (4.7 -> 2.6 GHz CLPC droop) ----------
typedef struct {
    int first_step_tick;
    int max_floor;
    int min_target_pm;
    double peak_mj_per_frame;
    double mean_mj_per_frame;
    int misses;
} thermal_res_t;

static thermal_res_t run_thermal_ramp(int gov_on) {
    sim_reset(gov_on);
    nvn_drs_gpu drs;
    nvn_drs_gpu_init(&drs, 75);
    drs.settle_n = 1;

    thermal_res_t out = { .first_step_tick = -1, .max_floor = 0, .min_target_pm = 750,
                          .peak_mj_per_frame = 0.0, .mean_mj_per_frame = 0.0, .misses = 0 };
    double heat = 0.15;
    double sum_mj = 0.0;
    const int TICKS = 120;

    for (int k = 0; k < TICKS; k++) {
        g_sim_now_ns += 250000000ull;
        double ramp = (double)k / (double)(TICKS - 1);
        double sc = drs_scale_of(drs.floor);
        double pw = 0.30 + 0.70 * sc * sc;
        double watts = (3.6 + 4.4 * ramp) * (0.42 + 0.58 * pw);
        heat += 0.048 * (watts - 3.6);
        if (heat < 0.0) heat = 0.0;
        if (heat > 2.5) heat = 2.5;

        int th = heat >= 1.55 ? 2 : (heat >= 0.65 ? 1 : 0);
        double pclk = 4.7 - 2.1 * fmin(1.0, heat / 1.85);
        double dvfs = 1.0 + 0.78 * fmax(0.0, heat - 0.40);
        double raw_busy = (0.64 + 0.20 * ramp) * pw * (1.0 + 0.20 * fmax(0.0, dvfs - 1.0));
        double fps = raw_busy > 0.90 ? (60.0 * 0.90 / raw_busy) : 60.0;
        double margin_ms = (0.94 - raw_busy) * 16.667;
        double mj = (watts * 1000.0) / fmax(fps, 1.0);
        if (mj > out.peak_mj_per_frame) out.peak_mj_per_frame = mj;
        sum_mj += mj;
        if (fps < 58.0 || margin_ms < 0.0) out.misses++;

        double load = nvn_drs_gpu_load(&drs, raw_busy, fps, 60.0, dvfs);
        if (gov_on && dm_gov_tick_250ms) {
            dm_gov_sample_t s;
            memset(&s, 0, sizeof s);
            s.now_ns = g_sim_now_ns;
            s.gpu_busy = (float)load;
            s.gpu_dvfs_ratio = (float)dvfs;
            s.pclk_ghz = (float)pclk;
            s.pclk_max_ghz = 4.7f;
            s.cpu_starve = (float)(0.04 + 0.08 * fmax(0.0, (4.7 - pclk) / 2.1));
            s.soc_watts = (float)watts;
            s.fps = (float)fps;
            s.target_fps = 60.0f;
            s.present_margin_ms = (float)margin_ms;
            s.drs_scale = (float)sc;
            s.avail_mb = 3400u;
            s.footprint_mb = 3100u;
            s.thermal_level = (uint8_t)th;
            s.pcores = 2u;
            dm_gov_tick_250ms(&s);
        }

        drs.target_pm = dm_gov_drs_target_pm(750, 0);
        if (drs.target_pm < out.min_target_pm) out.min_target_pm = drs.target_pm;

        char why[160];
        nvn_drs_gpu_window(&drs, g_sim_now_ns, load, pclk, drs.floor, 6, why, sizeof why);
        if (drs.floor > 0 && out.first_step_tick < 0) out.first_step_tick = k;
        if (drs.floor > out.max_floor) out.max_floor = drs.floor;
    }
    out.mean_mj_per_frame = sum_mj / (double)TICKS;
    return out;
}

// ---------- Scenario 2: Cool CPU City Burst (rt_over > 0, th == 0) ----------
typedef struct {
    int max_rt_pct;
    uint64_t min_rescue_ns;
    int total_overruns;
    int hitches;
} cpu_burst_res_t;

static cpu_burst_res_t run_cpu_burst(int gov_on) {
    sim_reset(gov_on);
    cpu_burst_res_t out = { .max_rt_pct = 145, .min_rescue_ns = 1500000ull,
                            .total_overruns = 0, .hitches = 0 };
    const double period_ms = 16.667;
    const double want[3] = { 11.4, 12.6, 3.4 }; // 27.4 ms = 164.4% aggregate demand
    double decl[3] = { 8.0, 9.0, 3.4 };

    for (int k = 0; k < 120; k++) {
        g_sim_now_ns += 250000000ull;
        int burst = (k >= 4 && k < 108);
        int pct = dm_gov_rt_budget_pct(145, 2, 0, 0);
        if (pct > out.max_rt_pct) out.max_rt_pct = pct;
        uint64_t rescue = dm_gov_rescue_ns(0, 1500000ull, 4000000ull);
        if (rescue < out.min_rescue_ns) out.min_rescue_ns = rescue;

        // Re-clamp all 3 RT slots with real nvn_rt_budget_clamp_ms
        double active[3] = { decl[0], decl[1], decl[2] };
        decl[NVN_RT_SLOT_ENCODE] = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_ENCODE, period_ms, want[2], active, 2, pct);
        active[NVN_RT_SLOT_ENCODE] = decl[NVN_RT_SLOT_ENCODE];
        decl[NVN_RT_SLOT_MAIN] = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_MAIN, period_ms, want[0], active, 2, pct);
        active[NVN_RT_SLOT_MAIN] = decl[NVN_RT_SLOT_MAIN];
        decl[NVN_RT_SLOT_REPLAY] = nvn_rt_budget_clamp_ms(NVN_RT_SLOT_REPLAY, period_ms, want[1], active, 2, pct);

        double decl_sum = decl[0] + decl[1] + decl[2];
        double shortfall = burst ? fmax(0.0, (want[0] + want[1] + want[2]) - decl_sum) : 0.0;
        uint32_t over_d = burst && shortfall > 0.15 ? (uint32_t)ceil(shortfall * 3.0) : 0u;
        out.total_overruns += (int)over_d;

        double rescue_factor = (double)rescue / 1500000.0;
        double eff_lat_ms = shortfall * 0.75 + (burst ? 0.65 * rescue_factor : 0.0);
        double margin_ms = 2.2 - eff_lat_ms;
        if (margin_ms < 0.0) out.hitches++;
        double fps = margin_ms < 0.0 ? (60.0 * 16.667 / (16.667 - margin_ms)) : 60.0;
        uint32_t wg_late = burst ? (uint32_t)fmin(1000.0, shortfall * 65.0 + 40.0 * rescue_factor) : 0u;

        if (gov_on && dm_gov_tick_250ms) {
            dm_gov_sample_t s;
            memset(&s, 0, sizeof s);
            s.now_ns = g_sim_now_ns;
            s.gpu_busy = 0.50f;
            s.gpu_dvfs_ratio = 1.0f;
            s.pclk_ghz = 4.7f;
            s.pclk_max_ghz = 4.7f;
            s.cpu_starve = (float)(shortfall / period_ms * 0.35 + (burst ? 0.10 : 0.0));
            s.soc_watts = 3.2f;
            s.fps = (float)fps;
            s.target_fps = 60.0f;
            s.present_margin_ms = (float)margin_ms;
            s.drs_scale = 1.0f;
            s.avail_mb = 3500u;
            s.footprint_mb = 3000u;
            s.rt_over_delta = over_d;
            s.wg_late_pm = wg_late;
            s.thermal_level = 0u;
            s.pcores = 2u;
            dm_gov_tick_250ms(&s);
        }
    }
    return out;
}

// ---------- Scenario 3: XNU RT Demotion Crisis (acq_dem > 0) ----------
typedef struct {
    int min_rt_pct;
    uint64_t min_spin_ns;
    int total_demotions;
    int recovery_tick;
    int misses;
} demotion_res_t;

static demotion_res_t run_demotion_crisis(int gov_on) {
    sim_reset(gov_on);
    demotion_res_t out = { .min_rt_pct = 145, .min_spin_ns = 15000ull,
                           .total_demotions = 0, .recovery_tick = 120, .misses = 0 };
    double crisis = 0.0;
    int recovered = 0;

    for (int k = 0; k < 120; k++) {
        g_sim_now_ns += 250000000ull;
        int th = 1;
        if (k == 8) crisis = 1.0;

        int pct = dm_gov_rt_budget_pct(145, 2, 0, th);
        if (pct < out.min_rt_pct) out.min_rt_pct = pct;
        uint64_t spin = dm_gov_spin_scale_ns(15000ull, th);
        if (spin < out.min_spin_ns) out.min_spin_ns = spin;

        uint32_t dem_d = 0u;
        uint32_t over_d = 0u;
        double margin_ms = 2.0;
        double fps = 60.0;
        if (crisis > 0.05) {
            dem_d = (pct <= 130 && spin == 0) ? 1u : 5u;
            over_d = (pct <= 130 && spin == 0) ? 1u : 3u;
            out.total_demotions += (int)dem_d;
            margin_ms = (pct <= 130 && spin == 0) ? 0.3 : -2.4;
            if (margin_ms < 0.0) {
                fps = 51.0;
                out.misses++;
            }
            // Pulling RT budget <= 130% and zeroing spin lets XNU RT fail-safe clear fast
            double drain = (pct <= 130 && spin == 0) ? 0.30 : 0.04;
            crisis -= drain;
            if (crisis <= 0.05 && !recovered) {
                recovered = 1;
                out.recovery_tick = k;
            }
        }

        if (gov_on && dm_gov_tick_250ms) {
            dm_gov_sample_t s;
            memset(&s, 0, sizeof s);
            s.now_ns = g_sim_now_ns;
            s.gpu_busy = 0.68f;
            s.gpu_dvfs_ratio = 1.15f;
            s.pclk_ghz = 3.8f;
            s.pclk_max_ghz = 4.7f;
            s.cpu_starve = (float)(crisis > 0.05 ? 0.35 : 0.04);
            s.soc_watts = 4.6f;
            s.fps = (float)fps;
            s.target_fps = 60.0f;
            s.present_margin_ms = (float)margin_ms;
            s.drs_scale = 1.0f;
            s.avail_mb = 3200u;
            s.footprint_mb = 3300u;
            s.rt_over_delta = over_d;
            s.acq_dem_delta = dem_d;
            s.wg_late_pm = crisis > 0.05 ? 320u : 0u;
            s.thermal_level = (uint8_t)th;
            s.pcores = 2u;
            dm_gov_tick_250ms(&s);
        }
    }
    return out;
}

// ---------- Scenario 4: Memory Growth / Leak Spell (avail 2600 -> 1500 MiB) ----------
typedef struct {
    int trim_calls;
    int max_trim_tier;
    int min_rec_free_cap;
    double min_avail_mb;
    int jetsam_breach;
} mem_res_t;

static mem_res_t run_memory_spell(int gov_on) {
    sim_reset(gov_on);
    mem_res_t out = { .trim_calls = 0, .max_trim_tier = 0, .min_rec_free_cap = 64,
                      .min_avail_mb = 2600.0, .jetsam_breach = 0 };
    double avail_mb = 2600.0;
    double foot_mb = 3400.0;
    int prev_cap = 64;

    for (int k = 0; k < 120; k++) {
        g_sim_now_ns += 250000000ull;
        avail_mb -= 13.5;
        foot_mb += 13.5;

        if (g_sim_trim_pending_tier > 0) {
            double reclaim = g_sim_trim_pending_tier >= 2 ? 115.0 : 75.0;
            avail_mb += reclaim;
            foot_mb -= reclaim;
            if (foot_mb < 2000.0) foot_mb = 2000.0;
            g_sim_trim_pending_tier = 0;
        }

        int cap = dm_gov_rec_free_cap(64);
        if (cap < prev_cap) {
            double saved = (double)(prev_cap - cap) * 0.5;
            avail_mb += saved;
            foot_mb -= saved;
            prev_cap = cap;
        }
        if (cap < out.min_rec_free_cap) out.min_rec_free_cap = cap;
        if (avail_mb < out.min_avail_mb) out.min_avail_mb = avail_mb;
        if (avail_mb < 1200.0) out.jetsam_breach = 1;

        uint32_t av_u = avail_mb > 0.0 ? (uint32_t)avail_mb : 0u;
        uint32_t fp_u = foot_mb > 0.0 ? (uint32_t)foot_mb : 0u;
        dm_gov_note_memory_mb(av_u, fp_u);

        if (gov_on && dm_gov_tick_250ms) {
            dm_gov_sample_t s;
            memset(&s, 0, sizeof s);
            s.now_ns = g_sim_now_ns;
            s.gpu_busy = 0.62f;
            s.gpu_dvfs_ratio = 1.05f;
            s.pclk_ghz = 4.5f;
            s.pclk_max_ghz = 4.7f;
            s.cpu_starve = 0.03f;
            s.soc_watts = 3.8f;
            s.fps = 60.0f;
            s.target_fps = 60.0f;
            s.present_margin_ms = 2.5f;
            s.drs_scale = 1.0f;
            s.avail_mb = av_u;
            s.footprint_mb = fp_u;
            s.thermal_level = 0u;
            s.pcores = 2u;
            dm_gov_tick_250ms(&s);
        }
    }
    out.trim_calls = g_sim_trim_calls;
    out.max_trim_tier = g_sim_trim_max_tier;
    return out;
}

int main(void) {
    // 1. Thermal Power-Ramp
    thermal_res_t th_base = run_thermal_ramp(0);
    thermal_res_t th_w54  = run_thermal_ramp(1);
    printf("SCENARIO1_THERMAL base(step=%d min_tgt=%d mean_mj=%.2f peak_mj=%.2f misses=%d) "
           "w54(step=%d min_tgt=%d mean_mj=%.2f peak_mj=%.2f misses=%d)\n",
           th_base.first_step_tick, th_base.min_target_pm, th_base.mean_mj_per_frame, th_base.peak_mj_per_frame, th_base.misses,
           th_w54.first_step_tick, th_w54.min_target_pm, th_w54.mean_mj_per_frame, th_w54.peak_mj_per_frame, th_w54.misses);
    assert(th_w54.min_target_pm < 750);
    assert(th_w54.first_step_tick >= 0 && (th_base.first_step_tick < 0 || th_w54.first_step_tick < th_base.first_step_tick));
    assert(th_w54.mean_mj_per_frame < th_base.mean_mj_per_frame);
    assert(th_w54.peak_mj_per_frame <= th_base.peak_mj_per_frame);
    assert(th_w54.misses <= th_base.misses);

    // 2. Cool CPU City Burst
    cpu_burst_res_t cb_base = run_cpu_burst(0);
    cpu_burst_res_t cb_w54  = run_cpu_burst(1);
    printf("SCENARIO2_CPU_BURST base(max_pct=%d min_rescue=%llu over=%d hitches=%d) "
           "w54(max_pct=%d min_rescue=%llu over=%d hitches=%d)\n",
           cb_base.max_rt_pct, (unsigned long long)cb_base.min_rescue_ns, cb_base.total_overruns, cb_base.hitches,
           cb_w54.max_rt_pct, (unsigned long long)cb_w54.min_rescue_ns, cb_w54.total_overruns, cb_w54.hitches);
    assert(cb_w54.max_rt_pct >= 155 && cb_w54.max_rt_pct <= 165);
    assert(cb_w54.min_rescue_ns < 1500000ull);
    assert(cb_w54.total_overruns < cb_base.total_overruns);
    assert(cb_w54.hitches <= cb_base.hitches);

    // 3. XNU RT Demotion Crisis
    demotion_res_t dm_base = run_demotion_crisis(0);
    demotion_res_t dm_w54  = run_demotion_crisis(1);
    printf("SCENARIO3_DEMOTION base(min_pct=%d min_spin=%llu dem=%d rec_tick=%d misses=%d) "
           "w54(min_pct=%d min_spin=%llu dem=%d rec_tick=%d misses=%d)\n",
           dm_base.min_rt_pct, (unsigned long long)dm_base.min_spin_ns, dm_base.total_demotions, dm_base.recovery_tick, dm_base.misses,
           dm_w54.min_rt_pct, (unsigned long long)dm_w54.min_spin_ns, dm_w54.total_demotions, dm_w54.recovery_tick, dm_w54.misses);
    assert(dm_w54.min_rt_pct <= 130);
    assert(dm_w54.min_spin_ns == 0ull);
    assert(dm_w54.total_demotions < dm_base.total_demotions);
    assert(dm_w54.recovery_tick < dm_base.recovery_tick);
    assert(dm_w54.misses <= dm_base.misses);

    // 4. Memory Growth / Leak Spell
    mem_res_t mem_base = run_memory_spell(0);
    mem_res_t mem_w54  = run_memory_spell(1);
    printf("SCENARIO4_MEMORY base(trims=%d tier=%d min_cap=%d min_avail=%.0f jetsam=%d) "
           "w54(trims=%d tier=%d min_cap=%d min_avail=%.0f jetsam=%d)\n",
           mem_base.trim_calls, mem_base.max_trim_tier, mem_base.min_rec_free_cap, mem_base.min_avail_mb, mem_base.jetsam_breach,
           mem_w54.trim_calls, mem_w54.max_trim_tier, mem_w54.min_rec_free_cap, mem_w54.min_avail_mb, mem_w54.jetsam_breach);
    assert(mem_w54.trim_calls > 0 && mem_w54.max_trim_tier >= 1);
    assert(mem_w54.min_rec_free_cap <= 16);
    assert(mem_w54.min_avail_mb > mem_base.min_avail_mb);

    // 5. User Env-Pin Override (with live hle_gov.c state active)
    assert(dm_gov_is_active() == 1);
    assert(dm_gov_drs_target_pm(750, 1) == 750);
    assert(dm_gov_drs_target_pm(800, 1) == 800);
    assert(dm_gov_rt_budget_pct(145, 2, 1, 0) == 145);
    assert(dm_gov_rt_budget_pct(145, 2, 1, 2) == 145);
    printf("SCENARIO5_ENV_PIN PASS\n");
    return 0;
}
"""


class TestW54ClpcDrsResidencyStatic(unittest.TestCase):
    def test_pure_lf_across_all_5_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"Missing owned file: {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

    def test_zero_new_dm_env_literals(self) -> None:
        # Strict allowlist check on headers + forbidden governor DM_* checks across all 4 C/ObjC files
        rt_src = NVN_RT_H.read_text(encoding="utf-8")
        self.assertEqual(set(re.findall(r'"(DM_[A-Z0-9_]+)"', rt_src)), set())

        rec_src = NVN_REC_H.read_text(encoding="utf-8")
        rec_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', rec_src))
        self.assertEqual(
            rec_dm,
            {
                "DM_NVN_CUT_HOLD",
                "DM_NVN_ENC_THREAD",
                "DM_NVN_PASS_REPEAT",
                "DM_NVN_REC_BLK",
                "DM_NVN_SUB_IDLE_FB",
                "DM_NVN_SUB_MERGE",
                "DM_NVN_UB_COPY_THREAD",
            },
            f"Unexpected DM_* literals in nvn_rec.h: {rec_dm}",
        )

        for p in C_OWNED_FILES:
            src = p.read_text(encoding="utf-8")
            bad = [m for m in re.findall(r'"(DM_[A-Z0-9_]+)"', src) if any(k in m for k in ("GOV", "HYPER"))]
            self.assertEqual(bad, [], f"Forbidden governor DM_* switch in {p.name}: {bad}")

        # Verify via git diff against HEAD when inside a git repo that zero new "DM_*" literals were added
        git_check = subprocess.run(
            ["git", "-C", str(REPO), "diff", "HEAD", "--", *[str(p) for p in C_OWNED_FILES]],
            capture_output=True,
            text=True,
        )
        if git_check.returncode == 0:
            added_lines = [
                ln[1:]
                for ln in git_check.stdout.splitlines()
                if ln.startswith("+") and not ln.startswith("+++")
            ]
            removed_lines = [
                ln[1:]
                for ln in git_check.stdout.splitlines()
                if ln.startswith("-") and not ln.startswith("---")
            ]
            added_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', "\n".join(added_lines)))
            removed_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', "\n".join(removed_lines)))
            self.assertEqual(
                added_dm - removed_dm,
                set(),
                f"New DM_* string literal(s) introduced in git diff: {added_dm - removed_dm}",
            )

    def test_aa_mpp_on_and_g_native_scale_untouched(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertRegex(
            aa_mpp_body,
            r"(?:\breturn\s+(?:0|\(?TARGET_OS_IPHONE(?:\s*&&\s*!TARGET_OS_MACCATALYST)?\)?\s*\?\s*1\s*:\s*0);|#else\s+return\s+0;\s*#endif)\s*$",
            "aa_mpp_on() body must stay untouched for W51-3 contract",
        )
        self.assertNotIn("dm_gov", aa_mpp_body)

        # Frozen Ounce+ g_native_scale must not be mutated by any governor hook
        gov_block = mtl.split("void mtl_gov_request_trim(int tier) {", 1)[1].split("\n}", 1)[0]
        self.assertNotIn("g_native_scale", gov_block)

    def test_nvn_rt_and_nvn_rec_contracts(self) -> None:
        rt = NVN_RT_H.read_text(encoding="utf-8")
        self.assertIn("static inline uint64_t nvn_rtw_over_count(const nvn_rtw *w)", rt)
        self.assertIn("NVN_RT_BUDGET_PCT_2P 145", rt)
        self.assertIn("static inline int nvn_rt_budget_pct_parse(", rt)
        self.assertIn("static inline double nvn_rt_budget_clamp_ms(", rt)
        self.assertIn("static inline int nvn_rt_enc_starved(", rt)

        rec = NVN_REC_H.read_text(encoding="utf-8")
        self.assertIn('#include "../../host/dm_gov.h"', rec)
        self.assertIn("static inline uint64_t ubc_poll_ns(void) { return dm_gov_poll_ns(nx_thermal_fast(), 2000); }", rec)
        self.assertIn("static inline uint64_t rec_poll_ns(void) { return dm_gov_poll_ns(nx_thermal_fast(), 2000); }", rec)
        self.assertIn("if (g_rb_nfree < dm_gov_rec_free_cap(REC_FREE_CAP))", rec)

    def test_nvn_mtl_governor_wiring(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn('#include "../../host/dm_gov.h"', mtl)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_gov_trim_last);", mtl)
        self.assertIn("void mtl_gov_request_trim(int tier)", mtl)
        body = mtl.split("void mtl_gov_request_trim(int tier) {", 1)[1].split("\n}", 1)[0]
        self.assertIn("if (tier <= 0 || !mem_trim_on()) return;", body)
        self.assertIn("cur == 1 || cur == 2", body)
        self.assertIn("GOV_TRIM_GAP_NS", body)
        self.assertIn("trim_req_raise(tier >= 2 ? TRIM_LOW : TRIM_FOOT);", body)
        self.assertGreaterEqual(mtl.count("dm_gov_note_memory_mb("), 4)

    def test_hle_nvn_governor_wiring(self) -> None:
        hle = HLE_NVN_C.read_text(encoding="utf-8")
        self.assertIn('#include "../../host/dm_gov.h"', hle)
        self.assertIn('#include "../../host/dm_spin.h"', hle)

        # dm_gfx_trim unloads governor MLModel
        trim_body = hle.split("uint64_t dm_gfx_trim(int level) {", 1)[1].split("\n}", 1)[0]
        self.assertIn("if (nvn_hyper_gov_trim) nvn_hyper_gov_trim(level);", trim_body)

        # RT budget pin + governor reader
        self.assertIn("DM_LINE(_Atomic int, g_rt_budget_pinned);", hle)
        rt_clamp_body = hle.split("static double nvn_rt_clamp_slot_ex(", 1)[1].split("\n}", 1)[0]
        self.assertIn("int base_pct = nvn_rt_budget_pct(pcores);", rt_clamp_body)
        self.assertIn(
            "int pct = dm_gov_rt_budget_pct(base_pct, pcores, atomic_load_explicit(&g_rt_budget_pinned, memory_order_relaxed), dm_thermal_fast());",
            rt_clamp_body,
        )

        # DRS target pin + governor reader + Battery Saver g_drs.hold preserved
        self.assertIn("static int g_drs_target_pinned = 0;", hle)
        self.assertIn("static int g_drs_base_target_pm = 750;", hle)
        drs_body = hle.split("static void drs_gpu_tick(uint64_t frame) {", 1)[1].split("\n}", 1)[0]
        self.assertIn("g_drs.hold = hold;", drs_body)
        self.assertIn("gov_sample_publish(", drs_body)
        self.assertIn("int base_pm = g_drs_base_target_pm;", drs_body)
        self.assertIn("g_drs.target_pm = dm_gov_drs_target_pm(base_pm, g_drs_target_pinned);", drs_body)
        self.assertLess(
            drs_body.index("dm_gov_drs_target_pm("),
            drs_body.index("nvn_drs_gpu_window("),
        )

        # Fallback 250 ms tick in nvn_heat_tick when DRS hasn't ticked in >= 300 ms
        heat_body = hle.split("void nvn_heat_tick(uint64_t presents) {", 1)[1].split("\n}", 1)[0]
        self.assertIn("300000000ull", heat_body)
        self.assertIn("gov_sample_publish(", heat_body)

        # Telemetry publisher details
        pub_body = hle.split("static void gov_sample_publish(", 1)[1].split("\n}", 1)[0]
        self.assertIn("dm_gov_set_title_id", pub_body)
        self.assertIn("nvn_rtw_over_count(", pub_body)
        self.assertIn("dm_frame_wg_counts_read(", pub_body)
        self.assertIn("dm_gov_tick_250ms(&samp);", pub_body)


class TestW54ClosedLoopModelPython(unittest.TestCase):
    """Cross-platform dynamical check verifying all 5 W54-3 scenarios and safety shields."""

    def test_zero_init_passthrough_and_env_pin_override(self) -> None:
        # Active == 0 preserves exact Wave 53 baselines
        self.assertEqual(_py_spin_scale_ns(15000, 0, 0, 0), 15000)
        self.assertEqual(_py_spin_scale_ns(15000, 1, 0, 0), 3750)
        self.assertEqual(_py_spin_scale_ns(15000, 2, 0, 256), 0)
        self.assertEqual(_py_rescue_ns(0, 1500000, 4000000, 0, 900000), 1500000)
        self.assertEqual(_py_poll_ns(0, 2000, 0, 0), 2000)
        self.assertEqual(_py_poll_ns(1, 2000, 1, 3000), 0)
        self.assertEqual(_py_rec_free_cap(64, 0, 16), 64)
        self.assertEqual(_py_rt_budget_pct(145, 2, 0, 0, 0, 20), 145)
        self.assertEqual(_py_drs_target_pm(750, 0, 0, -120), 750)

        # Scenario 5: env_pinned == 1 leaves DRS target and RT budget 100% untouched
        self.assertEqual(_py_drs_target_pm(750, 1, 1, -130), 750)
        self.assertEqual(_py_rt_budget_pct(145, 2, 1, 0, 1, 20), 145)
        self.assertEqual(_py_rt_budget_pct(145, 2, 1, 2, 1, -25), 145)
        # >2 P-cores stays untouched
        self.assertEqual(_py_rt_budget_pct(145, 12, 0, 0, 1, 20), 145)

    def test_four_a20_workloads_python_model(self) -> None:
        # 1. Thermal Power-Ramp: pre-cooling lowers peak mJ/frame with <= 0 added misses
        def sim_thermal(active: int):
            heat = 0.15
            floor = 0
            over_n = 0
            first_step = -1
            peak_mj = 0.0
            misses = 0
            for k in range(120):
                ramp = k / 119.0
                sc = max(0.5, 1.0 - 0.1 * floor)
                pw = 0.30 + 0.70 * sc * sc
                watts = (3.6 + 4.4 * ramp) * (0.42 + 0.58 * pw)
                heat = max(0.0, min(2.5, heat + 0.048 * (watts - 3.6)))
                th = 2 if heat >= 1.55 else (1 if heat >= 0.65 else 0)
                pclk = 4.7 - 2.1 * min(1.0, heat / 1.85)
                dvfs = 1.0 + 0.78 * max(0.0, heat - 0.40)
                busy = (0.64 + 0.20 * ramp) * pw * (1.0 + 0.20 * max(0.0, dvfs - 1.0))
                fps = 60.0 * 0.90 / busy if busy > 0.90 else 60.0
                if fps < 58.0:
                    misses += 1
                peak_mj = max(peak_mj, watts * 1000.0 / max(fps, 1.0))
                delta = -110 if (th >= 1 or pclk < 4.1 or watts > 4.8) else 0
                tgt = _py_drs_target_pm(750, 0, active, delta)
                if busy * 1000.0 > tgt:
                    over_n += 1
                    if over_n >= 2 and floor < 5:
                        floor += 1
                        over_n = 0
                        if first_step < 0:
                            first_step = k
                else:
                    over_n = 0
            return first_step, peak_mj, misses

        b_step, b_mj, b_miss = sim_thermal(0)
        w_step, w_mj, w_miss = sim_thermal(1)
        self.assertGreaterEqual(w_step, 0)
        self.assertLess(w_step, b_step)
        self.assertLess(w_mj, b_mj)
        self.assertLessEqual(w_miss, b_miss)

        # 2. Cool CPU City Burst: boosts RT budget 145 -> 165% and tightens rescue < 1.5 ms
        pct_b = _py_rt_budget_pct(145, 2, 0, 0, 0, 20)
        pct_w = _py_rt_budget_pct(145, 2, 0, 0, 1, 20)
        resc_w = _py_rescue_ns(0, 1500000, 4000000, 1, 1100000)
        self.assertEqual(pct_b, 145)
        self.assertTrue(155 <= pct_w <= 165)
        self.assertLess(resc_w, 1500000)
        self.assertGreater(_py_rt_clamp_sum(16.667, pct_w), _py_rt_clamp_sum(16.667, pct_b))

        # 3. XNU RT Demotion Crisis: pulls RT budget <= 130% and zeros spin immediately
        self.assertLessEqual(_py_rt_budget_pct(145, 2, 0, 1, 1, -20), 130)
        self.assertEqual(_py_spin_scale_ns(15000, 1, 1, 0), 0)

        # 4. Memory Growth / Leak Spell: shrinks rec_free_cap 64 -> 16
        self.assertEqual(_py_rec_free_cap(64, 0, 16), 64)
        self.assertEqual(_py_rec_free_cap(64, 1, 16), 16)


@unittest.skipUnless(sys.platform == "darwin", "Native C header + hle_gov.c closed-loop tests run on macOS")
class TestW54ClosedLoopDarwin(unittest.TestCase):
    def test_darwin_headers_passthrough_and_env_pins(self) -> None:
        self.assertTrue(DM_GOV_H.exists(), f"Missing {DM_GOV_H}")
        with tempfile.TemporaryDirectory(prefix="w54_hdr_") as td:
            tdir = Path(td)
            src = tdir / "hdr_contract.c"
            exe = tdir / "hdr_contract"
            src.write_text(HEADER_CONTRACT_C, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{HOST}", f"-I{NVN}",
                    str(src), "-lm", "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"Header contract compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, f"Header contract failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W54_HEADER_CONTRACT PASS", run.stdout)

    def test_darwin_closed_loop_simulator_with_hle_gov(self) -> None:
        if not HLE_GOV_C.exists():
            self.skipTest(f"{HLE_GOV_C} not present in isolated worktree yet")
        with tempfile.TemporaryDirectory(prefix="w54_sim_") as td:
            tdir = Path(td)
            gdir = _make_game_profile_dir(tdir)
            src = tdir / "closed_loop_sim.c"
            exe = tdir / "closed_loop_sim"
            src.write_text(CLOSED_LOOP_SIM_C, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-O2", "-g", "-Wall", "-Werror", "-Wno-unused-function",
                    f"-I{HOST}", f"-I{NVN}", f"-I{gdir}",
                    str(src), str(HLE_GOV_C), "-lm", "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"Closed-loop sim compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            if run.stdout:
                sys.stdout.write("\n[w54 closed-loop sim]\n" + run.stdout)
                sys.stdout.flush()
            self.assertEqual(run.returncode, 0, f"Closed-loop sim failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
            for tag in ("SCENARIO1_THERMAL", "SCENARIO2_CPU_BURST", "SCENARIO3_DEMOTION", "SCENARIO4_MEMORY", "SCENARIO5_ENV_PIN PASS"):
                self.assertIn(tag, run.stdout)


if __name__ == "__main__":
    unittest.main()
