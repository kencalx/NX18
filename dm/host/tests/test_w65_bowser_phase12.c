// Wave 65 Track 3 (W65-3): Bowser Phase 12 — Exogenous vs Causal Audio Underrun
// RLS Isolation & Cool-Device Auto-HDR Step-Aside Hysteresis unit tests.

#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "dm_gov.h"

// Controlled mock ANE hooks:
//   mode 0 = unrestricted neutral policy (u_base = {0, 0, 0, 0}; prev_restrictive == 0)
//   mode 1 = restrictive RT policy       (u_base = {0, -0.6, 0, 0}; pulls rt_budget_delta_pct <= -5)
static _Atomic int g_ane_mode = 0;
static _Atomic uint32_t g_ane_seq = 0;

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    atomic_fetch_add_explicit(&g_ane_seq, 1u, memory_order_relaxed);
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    int mode = atomic_load_explicit(&g_ane_mode, memory_order_relaxed);
    for (int i = 0; i < NX_GOV_LATENT; i++) out_y12[i] = 0.5f;
    out_y12[NX_GOV_LATENT + 0] = 0.0f;
    out_y12[NX_GOV_LATENT + 1] = (mode == 1) ? -0.6f : 0.0f;
    out_y12[NX_GOV_LATENT + 2] = 0.0f;
    out_y12[NX_GOV_LATENT + 3] = 0.0f;
    if (out_seq) *out_seq = atomic_load_explicit(&g_ane_seq, memory_order_relaxed);
    return 1;
}

uint32_t nvn_hyper_gov_pkg_hash32(void) {
    return 0x6512u;
}

static dm_gov_sample_t mk_sample(uint64_t t_ns, float gpu_busy, float watts) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = gpu_busy;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.8f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.03f;
    s.soc_watts = watts;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = 2.5f;
    s.drs_scale = 1.0f;
    s.avail_mb = 4096u;
    s.footprint_mb = 2500u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

static void assert_rails_in_5bit_mask(void) {
    uint32_t rf = dm_gov_rail_flags();
    assert((rf & ~0x1Fu) == 0u);
    assert(rf <= 0x1Fu);
}

static void warmup_unrestricted_rls(uint64_t *tp, uint8_t audio_load_q8) {
    dm_gov_reset_state();
    atomic_store_explicit(&g_ane_mode, 0, memory_order_relaxed);
    dm_gov_note_audio_rt_telemetry(audio_load_q8, 0u, 0);
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    // Verify governor is strictly non-restrictive (prev_restrictive == 0u).
    assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) > -25);
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) > -5);
    assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) >= 96);
}

static void test_abi_and_static_asserts(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "dm_gov_ctrl_line_t must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "dm_gov_telem_line_t must be 128 B");
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
}

static void test_exogenous_audio_underrun_isolation(uint64_t *tp) {
    // (a) Exogenous silent-queue underrun:
    //     prev_restrictive == 0u, audio_rt_load_q8 = 32 (< 140), rt_over_delta == 0u, th == 0.
    //     Must grant 8-tick RT budget relief (>= 0) with 0 RLS rollbacks and preserved online_norm_q10.
    warmup_unrestricted_rls(tp, 32u);
    uint32_t norm_before = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_before > 0u);

    // Propose negative RT budget on the underrun + relief ticks to verify 8-tick relief clamping >= 0.
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
        if (i == 0) {
            // Exact weight preservation on isolated exogenous underrun tick.
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_before);
        }
    }
    // 9th tick after relief expires: negative RT proposal takes effect.
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) < 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    }

    // Repeated silent-queue boot/loading underrun burst (5 ticks in a row): 0 rollbacks & exact norm preserved.
    warmup_unrestricted_rls(tp, 16u);
    uint32_t norm_burst = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    for (int i = 0; i < 5; i++) {
        dm_gov_note_audio_underrun();
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm_burst);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }
}

static void test_causal_audio_underrun_rollbacks(uint64_t *tp) {
    // (b1) prev_restrictive != 0u (governor pulled rt_budget_delta_pct <= -5) -> causal rollback + wipe + 8-tick relief.
    dm_gov_reset_state();
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);
    dm_gov_note_audio_rt_telemetry(32u, 0u, 0);
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -5);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }

    // (b2) audio_rt_load_q8 >= 140u (even with prev_restrictive == 0u, rt_over == 0, th == 0) -> causal rollback + wipe + 8-tick relief.
    warmup_unrestricted_rls(tp, 140u);
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }

    // (b3) rt_over_delta > 0u (even with prev_restrictive == 0u, audio_rt_load = 32, th == 0) -> causal rollback + wipe + 8-tick relief.
    warmup_unrestricted_rls(tp, 32u);
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        if (i == 0) s.rt_over_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }

    // (b4) th >= 1 (even with prev_restrictive == 0u, audio_rt_load = 32, rt_over == 0) -> causal rollback + wipe + 8-tick relief.
    warmup_unrestricted_rls(tp, 32u);
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.5f);
        s.thermal_level = 1u;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }
}

static void test_cool_device_autohdr_hysteresis(uint64_t *tp) {
    // (c1) Cool steady device (th == 0, !lp, gpu_busy = 0.42f < 0.62f), minor negative margin (-1.8 ms) for 6 ticks:
    //      Must NOT flicker NX_GOV_RAIL_AUTOHDR_STEP_ASIDE (threshold is -2.5 ms).
    dm_gov_reset_state();
    atomic_store_explicit(&g_ane_mode, 0, memory_order_relaxed);
    dm_gov_note_audio_rt_telemetry(32u, 0u, 0);
    for (int i = 0; i < 6; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.42f, 2.8f);
        s.present_margin_ms = -1.8f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
    }

    // (c2) Same cool steady device, margin = -2.8 ms (< -2.5 ms, > -3.5 ms):
    //      Ticks 1 & 2 stay 0; tick 3 trips NX_GOV_RAIL_AUTOHDR_STEP_ASIDE; 4 recovery ticks clear it.
    for (int k = 1; k <= 3; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.42f, 2.8f);
        s.present_margin_ms = -2.8f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (k < 3) {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        } else {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        }
    }
    for (int k = 1; k <= 4; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.42f, 2.8f);
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (k < 4) {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        } else {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        }
    }

    // (c3) Loaded GPU (th == 0, gpu_busy = 0.72f >= 0.62f), margin = -1.5 ms:
    //      Uses -1.0 ms threshold -> ticks 1 & 2 stay 0, tick 3 trips NX_GOV_RAIL_AUTOHDR_STEP_ASIDE.
    dm_gov_reset_state();
    for (int k = 1; k <= 3; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 4.0f);
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (k < 3) {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        } else {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        }
    }

    // (c4) Hard immediate steady step-aside (present_margin_ms = -3.8 ms <= -3.5 ms) on cool device:
    //      Must trip immediately on tick 1.
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.42f, 2.8f);
        s.present_margin_ms = -3.8f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
    }

    // (c5) Warm device (th == 1, gpu_busy = 0.42f), margin = -1.5 ms:
    //      Since th != 0, uses -1.0 ms threshold -> trips on tick 3.
    dm_gov_reset_state();
    for (int k = 1; k <= 3; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.42f, 3.2f);
        s.thermal_level = 1u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert_rails_in_5bit_mask();
        if (k < 3) {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        } else {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        }
    }
}

static void test_vrr_retention_ane_autohdr_and_phase9_guards(uint64_t *tp) {
    // (d1) Cool device (th == 0, !lp) never drops to VRR 40/48 Hz; warm/LPM latches 48 Hz and
    //      retains it when caller reports base_target_fps = 60, applied target_fps = 48, fps = 48
    //      without self-wiping or falsely triggering Phase 9 sub-target down-step.
    dm_gov_reset_state();
    dm_gov_note_host_scale_state(0, 0u, 0);
    for (int k = 0; k < 12; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.90f, 6.8f);
        s.thermal_level = 0u;
        s.low_power = 0u;
        s.base_target_fps = 60.0f;
        s.target_fps = 60.0f;
        s.gpu_dvfs_ratio = 2.4f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 4.0f);
        s.thermal_level = 0u;
        s.low_power = 1u;
        s.base_target_fps = 60.0f;
        s.target_fps = 60.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 48u);
    // Keep feeding base_target_fps = 60 with applied target_fps = 48, fps = 48: must retain 48 Hz!
    for (int k = 0; k < 6; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.6f);
        s.thermal_level = 0u;
        s.low_power = 1u;
        s.base_target_fps = 60.0f;
        s.target_fps = 48.0f;
        s.fps = 48.0f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 48u);
    }

    // (d2) Dedicated-ANE Auto-HDR ignores GPU negative present_margin_ms at th < 2 and isolated single-frame
    //      scene-cut misses (fg_ane_miss_delta == 1), steps aside on sustained ANE contention (>= 4 misses or
    //      two consecutive ticks with >= 2 misses), and holds 4 clear ticks (1.0 s) before resuming.
    dm_gov_reset_state();
    dm_gov_note_autohdr_ane(1);
    for (int k = 0; k < 6; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.present_margin_ms = -5.0f;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
    }
    // Isolated single cut miss does not flap dedicated-ANE Auto-HDR.
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.present_margin_ms = -1.0f;
        s.fg_ane_miss_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
    }
    // Sustained burst (>= 4 misses in one window) trips immediately and requires 4 clear ticks to resume.
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.present_margin_ms = -1.0f;
        s.fg_ane_miss_delta = 4u;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
    }
    for (int k = 1; k <= 4; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.present_margin_ms = 2.0f;
        s.fg_ane_miss_delta = 0u;
        dm_gov_tick_250ms(&s);
        if (k < 4) {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        } else {
            assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        }
    }
    dm_gov_note_autohdr_ane(0);

    // (d3) Phase 9 footprint 4800/4400 MB hysteresis (gated by tight avail_mb < 2400 MB) & 8 s (32-tick) clock_kick hold.
    dm_gov_reset_state();
    dm_gov_note_host_scale_state(1, 0u, 0);
    // Ample OS headroom (avail_mb = 3200 MB >= 2400 MB): footprint 4850 MB does NOT force live RT resize.
    for (int k = 0; k < 6; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.45f, 2.8f);
        s.footprint_mb = 4850u;
        s.avail_mb = 3200u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 0u);
    }
    // Tight OS headroom (avail_mb = 2200 MB < 2400 MB) with footprint 4850 MB steps down to 1.25x.
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.45f, 2.8f);
        s.footprint_mb = 4850u;
        s.avail_mb = 2200u;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_host_scale_step() == 1u);
    // Inside [4400, 4800) hysteresis band: must NOT step back up even over 40 cool ticks (10 s).
    for (int k = 0; k < 40; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.40f, 2.6f);
        s.footprint_mb = 4550u;
        s.avail_mb = 3200u;
        s.present_margin_ms = 3.5f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 1u);
    }
    // Below 4400 MB: steps back up to 0 after 16 ticks (8 s dwell already elapsed).
    for (int k = 0; k < 16; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.40f, 2.6f);
        s.footprint_mb = 4300u;
        s.avail_mb = 3200u;
        s.present_margin_ms = 3.5f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_host_scale_step() == 0u);

    // clock_kick holds Phase 9 steady for 32 ticks (8 s) against transient negative margin / low fps.
    dm_gov_reset_state();
    dm_gov_note_host_scale_state(1, 0u, 0);
    dm_gov_note_clock_kick();
    for (int k = 0; k < 31; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.88f, 3.8f);
        s.fps = 38.0f;
        s.target_fps = 60.0f;
        s.base_target_fps = 60.0f;
        s.present_margin_ms = -3.0f;
        s.gpu_dvfs_ratio = 1.4f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_host_scale_step() == 0u);
    }
    // After 8 s hold expires, sustained load steps Phase 9 down cleanly.
    for (int k = 0; k < 6; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.88f, 3.8f);
        s.fps = 38.0f;
        s.target_fps = 60.0f;
        s.base_target_fps = 60.0f;
        s.present_margin_ms = -3.0f;
        s.gpu_dvfs_ratio = 1.4f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_host_scale_step() == 1u);
}

static void test_base_target_fps_clamp(uint64_t *tp) {
    // When a game sustains present interval 2 (base_target_fps = 30, link locked to 30 Hz) while drs_target_fps reports 60,
    // Bowser must score 29.9 fps against eff_target_fps = 30 (on target) rather than 60 (50% collapse), avoiding false
    // Hitch Shields, RLS rollbacks, and Auto-HDR cadence step-downs.
    dm_gov_reset_state();
    atomic_store_explicit(&g_ane_mode, 1, memory_order_relaxed);   // restrictive policy: a false 29.9/60 shortfall would trigger causal_fps_drop rollbacks
    for (int k = 0; k < 24; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.25f, 1.4f);
        s.fps = 29.9f;
        s.target_fps = 60.0f;
        s.base_target_fps = 30.0f;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
    assert(dm_gov_autohdr_cadence() <= 2u);
    assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
    assert(dm_gov_shield_flags() == 0u);
}

int main(void) {
    uint64_t t = 1000000000ull;
    test_abi_and_static_asserts();
    test_exogenous_audio_underrun_isolation(&t);
    test_causal_audio_underrun_rollbacks(&t);
    test_cool_device_autohdr_hysteresis(&t);
    test_vrr_retention_ane_autohdr_and_phase9_guards(&t);
    test_base_target_fps_clamp(&t);
    puts("PASS: test_w65_bowser_phase12");
    return 0;
}
