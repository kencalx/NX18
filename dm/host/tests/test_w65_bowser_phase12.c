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

int main(void) {
    uint64_t t = 1000000000ull;
    test_abi_and_static_asserts();
    test_exogenous_audio_underrun_isolation(&t);
    test_causal_audio_underrun_rollbacks(&t);
    test_cool_device_autohdr_hysteresis(&t);
    puts("PASS: test_w65_bowser_phase12");
    return 0;
}
