// Wave 64 Track 3 (W64-3): Bowser Phase 11 — Live Metal 4 MTLResidencySet Working-Set
// Governance & 2-P-Core Mid-CB Parallel rec_t RT Budget Awareness unit tests.

#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#include "dm_gov.h"

static _Atomic uint32_t g_test_mtl_trim_calls;
static _Atomic int g_test_mtl_last_tier;

void mtl_gov_request_trim(int tier) {
    atomic_fetch_add_explicit(&g_test_mtl_trim_calls, 1u, memory_order_relaxed);
    atomic_store_explicit(&g_test_mtl_last_tier, tier, memory_order_relaxed);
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

static void test_abi_and_gpu_res_packing(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "dm_gov_ctrl_line_t must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "dm_gov_telem_line_t must be 128 B");
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
    assert(NX_GOV_PHASE11_API == 1);

    dm_gov_reset_state();
    assert(dm_gov_gpu_res_permille() == 0u);
    assert(dm_gov_gpu_sync_stalls() == 0u);
    assert(dm_gov_gpu_res_trims() == 0u);

    dm_gov_note_gpu_residency(885u, 142u);
    assert(dm_gov_gpu_res_permille() == 885u);
    assert(dm_gov_gpu_sync_stalls() == 142u);

    // Clamping checks: res_pm <= 4095, sync_stalls <= 65535.
    dm_gov_note_gpu_residency(99999u, 123456u);
    assert(dm_gov_gpu_res_permille() == 4095u);
    assert(dm_gov_gpu_sync_stalls() == 65535u);

    dm_gov_reset_state();
    assert(dm_gov_gpu_res_permille() == 0u);
    assert(dm_gov_gpu_sync_stalls() == 0u);
    assert(dm_gov_gpu_res_trims() == 0u);
}

static void test_gpu_residency_shield_tier1_cooldown_and_cold_wake(uint64_t *tp) {
    dm_gov_reset_state();
    atomic_store_explicit(&g_test_mtl_trim_calls, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_test_mtl_last_tier, 0, memory_order_relaxed);

    // 1) Enter cold-sleep with abundant CPU RAM (avail_mb = 4096, footprint_mb = 2500, low GPU busy).
    for (int i = 0; i < 10; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.30f, 2.0f);
        s.present_margin_ms = 4.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_cold_sleeping() == 1);
    assert(dm_gov_gpu_res_trims() == 0u);

    // 2) Spike GPU residency to 860 permille (86%) with abundant CPU RAM & active PSO burst:
    //    Must wake from cold-sleep, force NX_GOV_RAIL_PAUSE_TEX_ANE, clear NX_GOV_SHIELD_DEFER_SWEEPS,
    //    and fire Tier 1 trim on tick 0, then respect 6-tick (1.5 s) hysteresis cooldown!
    dm_gov_note_gpu_residency(860u, 12u);
    dm_gov_note_pso_compile(2u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.30f, 2.0f);
        s.present_margin_ms = 4.0f;
        s.avail_mb = 4096u;
        s.footprint_mb = 2500u;
        dm_gov_tick_250ms(&s);

        assert(dm_gov_is_cold_sleeping() == 0);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_DEFER_SWEEPS) == 0u);
        assert(dm_gov_shield_defer_sweeps() == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 1u);
        assert(dm_gov_gpu_res_trims() == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.trims_fired) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_epoch) == 1u);
        assert(atomic_load(&g_test_mtl_trim_calls) == 1u);
        assert(atomic_load(&g_test_mtl_last_tier) == 1);
    }

    // 3) Next 5 ticks at 900 permille (< 940) stay suppressed by the 6-tick cooldown.
    dm_gov_note_gpu_residency(900u, 8u);
    for (int k = 1; k <= 5; k++) {
        dm_gov_note_pso_compile(2u);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.35f, 2.2f);
        s.avail_mb = 4096u;
        s.footprint_mb = 2500u;
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
        assert((dm_gov_shield_flags() & NX_GOV_SHIELD_DEFER_SWEEPS) == 0u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 1u);
        assert(dm_gov_gpu_res_trims() == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.trims_fired) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_epoch) == 1u);
    }

    // 4) 6th tick after initial trim (1.5 s elapsed): fires 2nd Tier 1 trim!
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.35f, 2.2f);
        s.avail_mb = 4096u;
        s.footprint_mb = 2500u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_gpu_res_trims() == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.trims_fired) == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_epoch) == 2u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 1u);
        assert(atomic_load(&g_test_mtl_trim_calls) == 2u);
        assert(atomic_load(&g_test_mtl_last_tier) == 1);
    }

    // 5) Immediate Tier 2 escalation on the VERY NEXT tick when gpu_res_pm >= 940 (bypasses cooldown!).
    dm_gov_note_gpu_residency(940u, 25u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.40f, 2.4f);
        s.avail_mb = 4096u;
        s.footprint_mb = 2500u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_gpu_res_trims() == 3u);
        assert(atomic_load(&dm_gov_ctrl_line_.trims_fired) == 3u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_epoch) == 3u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 2u);
        assert(atomic_load(&g_test_mtl_trim_calls) == 3u);
        assert(atomic_load(&g_test_mtl_last_tier) == 2);
        assert((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    // 6) Sustained >= 940 stays throttled by the 6-tick cooldown after Tier 2 already fired.
    for (int k = 1; k <= 5; k++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.40f, 2.4f);
        s.avail_mb = 4096u;
        s.footprint_mb = 2500u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_gpu_res_trims() == 3u);
        assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 2u);
    }

    // 7) 0-FPS loading heartbeat also respects GPU residency >= 860 and wakes from cold-sleep.
    dm_gov_reset_state();
    atomic_store_explicit(&g_test_mtl_trim_calls, 0u, memory_order_relaxed);
    for (int i = 0; i < 10; i++) {
        dm_gov_heartbeat_nopresent(*tp += 250000000ull, 4096u, 2500u, 0, 0);
    }
    assert(dm_gov_is_cold_sleeping() == 1);
    dm_gov_note_gpu_residency(950u, 0u);
    dm_gov_heartbeat_nopresent(*tp += 250000000ull, 4096u, 2500u, 0, 0);
    assert(dm_gov_is_cold_sleeping() == 0);
    assert(dm_gov_gpu_res_trims() == 1u);
    assert(atomic_load(&dm_gov_ctrl_line_.trim_tier) == 2u);
    assert((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
    assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
}

static void test_parallel_2p_core_rt_budget_and_rls_immunity(uint64_t *tp) {
    dm_gov_reset_state();

    // 1) On 2-P-core device with topo_draws >= 500, th == 0, present_margin_ms >= 1.0, acq_dem_delta == 0:
    //    Even when pclk drops below 0.68x with elevated cpu_starve (which would normally clamp rt_delta to -15%),
    //    rt_budget_delta_pct must be floored >= 0!
    dm_gov_note_scene_topology(20u, 520u, 300u, 0);
    for (int i = 0; i < 6; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        s.pcores = 2u;
        s.thermal_level = 0u;
        s.present_margin_ms = 1.2f;
        s.acq_dem_delta = 0u;
        s.pclk_ghz = 2.0f;
        s.pclk_max_ghz = 4.0f;
        s.cpu_starve = 0.25f;
        s.wg_late_pm = 120u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
        assert(dm_gov_rt_budget_pct(145, 2, 0, 0) >= 145);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    // 2) Contrast: when topo_draws < 500 under identical pclk droop + cpu_starve, negative clamp still applies.
    dm_gov_note_scene_topology(12u, 200u, 100u, 0);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        s.pcores = 2u;
        s.thermal_level = 0u;
        s.present_margin_ms = 1.2f;
        s.acq_dem_delta = 0u;
        s.pclk_ghz = 2.0f;
        s.pclk_max_ghz = 4.0f;
        s.cpu_starve = 0.25f;
        s.wg_late_pm = 120u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -15);
    }

    // 3) Real XNU RT demotion (acq_dem_delta > 0) ALWAYS clamps negative even when topo_draws >= 500.
    dm_gov_note_scene_topology(20u, 650u, 320u, 0);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        s.pcores = 2u;
        s.thermal_level = 0u;
        s.present_margin_ms = 2.0f;
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -15);
    }

    // 4) Online RLS rollback immunity for benign rt_over_delta == 1 during active topo_draws >= 500 bursts
    //    on 2-P-core devices, while severe rt_over_delta >= 2 with negative margin still triggers rollback.
    dm_gov_reset_state();
    dm_gov_note_scene_topology(24u, 640u, 350u, 1);
    for (int i = 0; i < 20; i++) {
        dm_gov_note_scene_topology(24u, 640u, 350u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.72f, 3.9f);
        s.pcores = 2u;
        s.rt_over_delta = 1u;
        s.present_margin_ms = 1.8f;
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm_trained = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_trained > 5u);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);

    // Benign rt_over_delta == 1 during topo_draws >= 500 (even with negative present margin): 0 rollbacks!
    for (int i = 0; i < 4; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.76f, 4.0f);
        s.pcores = 2u;
        s.rt_over_delta = 1u;
        s.present_margin_ms = -1.2f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 0u);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    // Real severe overrun (rt_over_delta >= 2 + negative margin) still triggers RLS rollback cleanly.
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 4.4f);
        s.pcores = 2u;
        s.rt_over_delta = 2u;
        s.present_margin_ms = -1.5f;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
    }
}

int main(void) {
    uint64_t t = 1000000000ull;
    test_abi_and_gpu_res_packing();
    test_gpu_residency_shield_tier1_cooldown_and_cold_wake(&t);
    test_parallel_2p_core_rt_budget_and_rls_immunity(&t);
    puts("PASS: test_w64_bowser_phase11");
    return 0;
}
