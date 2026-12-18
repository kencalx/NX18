// Wave 63 Track 2 (W63-2): Bowser Phase 10 — Voluntary Cool CLPC P-Core Awareness,
// OOT Cool-Device DRS Guard, RLS Rollback Storm Elimination, Transition-Aware Auto-HDR
// Hold-Through, VRR Inhibition Sync & High-Footprint rec_free_cap unit tests.

#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "dm_gov.h"
#include "nvn_drs_gpu.h"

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
    s.present_margin_ms = 2.0f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3200u;
    s.footprint_mb = 2000u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

static int sim_lean_acq_demote_should_sample(int power_detail, int rt_on, int gov_active, uint64_t frame) {
    if (!rt_on) return 0;
    if (!power_detail) {
        if (!gov_active || (frame & 31u) != 0u) return 0;
    }
    return 1;
}

static void test_abi_and_os_mp_hold_packing(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "dm_gov_ctrl_line_t must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "dm_gov_telem_line_t must be 128 B");
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
    assert(NX_GOV_OS_VRR_INHIBIT_BIT == (1u << 24));

    dm_gov_reset_state();
    assert(dm_gov_vrr_inhibited() == 0);

    // Pack OS memory pressure (bit 0), audio RT (bits 8..19), host scale (bits 20..23), and VRR inhibit (bit 24) together.
    dm_gov_note_os_memory_pressure(1);
    dm_gov_note_audio_rt_telemetry(210u, 1u, 1);
    dm_gov_note_host_scale_state(1, 2u, 1);
    dm_gov_note_vrr_inhibit(1);

    assert((atomic_load(&dm_gov_telem_line_.os_mp_hold) & NX_GOV_OS_MP_HOLD_BIT) != 0u);
    assert(dm_gov_audio_rt_load_q8() == 210u);
    assert(dm_gov_audio_rt_spatial_tier() == 1u);
    assert(dm_gov_audio_rt_surr_active() == 1);
    assert(dm_gov_host_scale_eligible() == 1);
    assert(dm_gov_host_scale_cur_step() == 2u);
    assert(dm_gov_vrr_inhibited() == 1);

    // Toggling other fields must preserve bit 24, and clearing bit 24 must preserve all other fields.
    dm_gov_note_os_memory_pressure(0);
    dm_gov_note_host_scale_state(1, 1u, 0);
    assert(dm_gov_vrr_inhibited() == 1);
    assert(dm_gov_audio_rt_load_q8() == 210u);

    dm_gov_note_vrr_inhibit(0);
    assert(dm_gov_vrr_inhibited() == 0);
    assert(dm_gov_audio_rt_load_q8() == 210u);
    assert(dm_gov_host_scale_cur_step() == 1u);
    assert(dm_gov_take_host_scale_transition() == 1);
}

static void test_voluntary_cool_pclk(uint64_t *tp) {
    // Compare reward at full clock vs cool 60 fps voluntary 1.44 GHz CLPC parking.
    dm_gov_reset_state();
    dm_gov_sample_t s_full = mk_sample(*tp += 250000000ull, 0.50f, 3.0f);
    s_full.pclk_ghz = 4.0f;
    s_full.pclk_max_ghz = 4.0f;
    dm_gov_tick_250ms(&s_full);
    int32_t r_full = atomic_load(&dm_gov_ctrl_line_.reward_q10);

    dm_gov_reset_state();
    for (int i = 0; i < 6; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.50f, 3.0f);
        s.pclk_ghz = 1.44f;
        s.pclk_max_ghz = 4.0f;
        s.cpu_starve = 0.05f;
        s.wg_late_pm = 20u;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 96);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) <= 400);
        assert(dm_gov_pcore_floor() == 1);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.reward_q10) == r_full);
        }
    }

    // Because prev_restrictive stayed 0u during cool CLPC parking, a sudden non-causal FPS drop must NOT rollback RLS.
    uint32_t rb_before = atomic_load(&dm_gov_ctrl_line_.rollbacks);
    for (int i = 0; i < 3; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.50f, 3.0f);
        s.pclk_ghz = 1.44f;
        s.pclk_max_ghz = 4.0f;
        s.fps = 48.0f;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    // On the first tick with fps = 48 (fps_ratio = 0.80 < 0.96), voluntary_cool_pclk turns OFF -> rt_delta_pct drops to -15.
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -15);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) <= rb_before + 1u);
}

static void test_oot_cool_drs_guard(void) {
    // 1) Cool device with GPU clock room (probe_ratio >= 1.5, raw_busy < 0.55):
    //    nvn_drs_gpu_load must NOT inflate clock_bpm by tgt/fps, and drs_pclk = 0.0 keeps floor == 0.
    nvn_drs_gpu c;
    nvn_drs_gpu_init(&c, 75);
    uint64_t now = 1000000000ull;
    // Prime clk_max to 4.4 GHz on an initial window
    double ld0 = nvn_drs_gpu_load(&c, 0.40, 60.0, 60.0, 1.0);
    (void)nvn_drs_gpu_window(&c, now, ld0, 4.4, 0, 8, NULL, 0);
    assert(c.floor == 0);

    for (int i = 0; i < 20; i++) {
        now += 250000000ull;
        double raw_busy = 0.45;
        double load = nvn_drs_gpu_load(&c, raw_busy, 48.0, 60.0, 1.85);
        assert(c.gpu_room == 1);
        assert(c.clock_bpm == 450); // No tgt/fps inflation while gpu_room == 1
        double drs_pclk = (c.gpu_room && raw_busy < 0.55) ? 0.0 : 1.44;
        int k = nvn_drs_gpu_window(&c, now, load, drs_pclk, c.floor, 8, NULL, 0);
        assert(k == NVN_DRS_NONE);
        assert(c.floor == 0);
    }
    assert(c.s_down_clock == 0u);

    // 2) Power-capped device without GPU room (probe_ratio == 0.0, as in standalone t_drs_gpu):
    //    tgt/fps inflation (0.45 * 60/48 = 0.5625 -> 563) and clock-floor step-down remain 100% active!
    nvn_drs_gpu c2;
    nvn_drs_gpu_init(&c2, 75);
    now = 1000000000ull;
    ld0 = nvn_drs_gpu_load(&c2, 0.40, 60.0, 60.0, 0.0);
    (void)nvn_drs_gpu_window(&c2, now, ld0, 4.4, 0, 8, NULL, 0);
    int stepped = 0;
    for (int i = 0; i < 12; i++) {
        now += 250000000ull;
        double load = nvn_drs_gpu_load(&c2, 0.45, 48.0, 60.0, 0.0);
        assert(c2.gpu_room == 0);
        assert(c2.clock_bpm == 563);
        int k = nvn_drs_gpu_window(&c2, now, load, 1.44, c2.floor, 8, NULL, 0);
        if (k == NVN_DRS_DOWN_CLOCK) stepped = 1;
    }
    assert(stepped == 1);
    assert(c2.floor >= 1);
}

static void test_rls_rollback_storm_and_hitch_isolation(uint64_t *tp) {
    dm_gov_reset_state();
    // Train bucket 2 online weights cleanly with prev_restrictive == 0u.
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 20; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 4.0f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm0 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm0 > 10u);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);

    // 1) < 500 ms room-load hitch (80 ms = 800 * 100 us >= 2.5 * 16.7 ms) with prev_restrictive == 0u
    //    must set exog_transition -> rls_isolate = 1 -> zero rollbacks & weights preserved!
    dm_gov_note_present_gap_100us(800u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 4.8f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm0);
    }

    // 2) Sustained rt_over_delta >= 2 + negative margin (no hitch) must NOT storm rollbacks during
    //    the 8-tick pause window and must flush sub-epsilon weights cleanly to 0.0f!
    for (int k = 1; k <= 25; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.82f, 4.8f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        if (k <= 9) {
            // Tick 1 fires rollback #1; ticks 2..9 are inside the 8-tick pause window -> strictly 1 rollback!
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
        }
    }
    uint32_t rb_final = atomic_load(&dm_gov_ctrl_line_.rollbacks);
    assert(rb_final >= 1u && rb_final <= 3u);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);

    // 3) Hard emergency (acq_dem_delta > 0) still wipes immediately even during an active pause window.
    dm_gov_reset_state();
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 20; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 4.0f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 10u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.82f, 4.8f);
        s.rt_over_delta = 3u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
    }
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.82f, 4.8f);
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    }
}

static void test_transition_autohdr_and_margin_dedup(uint64_t *tp) {
    // 1) Steady non-transition frame (presents_est = 15 >= 14, no hitch/shield/exog) with -3.8 ms
    //    must still trip Auto-HDR step-aside on tick 1 (preserving W61 contract).
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        s.present_margin_ms = -3.8f;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    // 2) Transition frame (PSO compile / multi-frame hitch / low presents_est <= 2) with -4.2 ms
    //    routes through ah_late_streak >= 3u instead of immediate tick-1 step-aside.
    dm_gov_reset_state();
    for (int k = 1; k <= 3; k++) {
        dm_gov_note_pso_compile(1u);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        s.present_margin_ms = -4.2f;
        dm_gov_tick_250ms(&s);
        if (k < 3) assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        else assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
    }

    // 3) Low-present transition (fps = 4.0 -> presents_est = 1 <= 2) holds through ticks 1..2 and trips on tick 3.
    dm_gov_reset_state();
    for (int k = 1; k <= 3; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.55f, 3.4f);
        s.fps = 4.0f;
        s.present_margin_ms = -4.0f;
        dm_gov_tick_250ms(&s);
        if (k < 3) assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) == 0u);
        else assert((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
    }

    // 4) Stale negative present_margin_us cleared to +2000 us on 0-present heartbeat.
    dm_gov_reset_state();
    dm_gov_note_present_margin_us(-4500, 0u);
    assert(dm_gov_present_margin_us() == -4500);
    dm_gov_heartbeat_nopresent(*tp += 500000000ull, 3000u, 2200u, 0, 0);
    assert(dm_gov_present_margin_us() == 2000);
}

static void test_vrr_inhibit_and_cool_strain_gate(uint64_t *tp) {
    // 1) Cool device (th == 0, lp == 0) with high therm_pressure but NO pacing strain
    //    (fps == 60/60, present_margin_ms == +2.0 ms, gpu_busy == 0.70 <= 0.82) must NOT drop to 48/40 Hz!
    dm_gov_reset_state();
    for (int k = 0; k < 25; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.70f, 6.8f);
        s.thermal_level = 0u;
        s.low_power = 0u;
        s.fps = 60.0f;
        s.target_fps = 60.0f;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }

    // 2) Cool device (th == 0, lp == 0) NEVER drops to 40/48 Hz even under high GPU busy/DVFS;
    //    real thermal strain (th == 2, gpu_busy = 0.88, dvfs = 2.35) latches 40 Hz after 4 ticks.
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.88f, 5.2f);
        s.thermal_level = 0u;
        s.low_power = 0u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.88f, 5.2f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);

    // 3) Setting NX_GOV_OS_VRR_INHIBIT_BIT immediately forces cadence_target_hz == 0u even at th == 2!
    dm_gov_note_vrr_inhibit(1);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.92f, 5.5f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.4f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }

    // 4) Clearing NX_GOV_OS_VRR_INHIBIT_BIT allows VRR cadence to engage cleanly again under strain.
    dm_gov_note_vrr_inhibit(0);
    for (int k = 0; k < 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.90f, 5.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);
    assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
}

static void test_high_footprint_rec_free_cap_and_lean_sensor(uint64_t *tp) {
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.6f);
        s.avail_mb = 3200u;
        s.footprint_mb = 4799u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_rec_free_cap(64) == 64);
    }
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.6f);
        s.avail_mb = 3200u;
        s.footprint_mb = 4800u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_rec_free_cap(64) == 32);
    }
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.6f);
        s.avail_mb = 1800u;
        s.footprint_mb = 5000u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_rec_free_cap(64) == 16);
    }

    // Lean-mode (power_detail == 0) RT demotion sensor gate: samples quietly every 32 frames when Bowser active.
    assert(sim_lean_acq_demote_should_sample(0, 1, 0, 0u) == 0);
    assert(sim_lean_acq_demote_should_sample(0, 1, 1, 0u) == 1);
    assert(sim_lean_acq_demote_should_sample(0, 1, 1, 1u) == 0);
    assert(sim_lean_acq_demote_should_sample(0, 1, 1, 31u) == 0);
    assert(sim_lean_acq_demote_should_sample(0, 1, 1, 32u) == 1);
    assert(sim_lean_acq_demote_should_sample(1, 1, 0, 5u) == 1);
    assert(sim_lean_acq_demote_should_sample(1, 0, 1, 0u) == 0);
}

int main(void) {
    uint64_t t = 1000000000ull;
    test_abi_and_os_mp_hold_packing();
    test_voluntary_cool_pclk(&t);
    test_oot_cool_drs_guard();
    test_rls_rollback_storm_and_hitch_isolation(&t);
    test_transition_autohdr_and_margin_dedup(&t);
    test_vrr_inhibit_and_cool_strain_gate(&t);
    test_high_footprint_rec_free_cap_and_lean_sensor(&t);
    puts("PASS: test_w63_bowser_phase10");
    return 0;
}
