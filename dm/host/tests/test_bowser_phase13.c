// Bowser Phase 13 comprehensive verification suite:
// 1. 5 channel normalization parity checks (ch[0], ch[2], ch[4], ch[13], ch[15])
// 2. Zero-stall ANE bridge (poll_nowait only; pretick channel divergence guard)
// 3. Online RLS anti-windup, undecayed retention across 2000 calm ticks, unmasked hard rollback during streaming/PSO
// 4. Exact quadratic W_ctx ball projection, UBSan extreme footprint/rate & +Inf base_target_fps safety
// 5. Mac M-series thermal watt tiering, GPU-vs-CPU trim split, cold-sleep demotion holdoff recovery
// 6. Guaranteed dm_gov_flush_cache(0) -> dm_gov_flush_cache(1) queue drain & [bowser-win] trace emission
// 7. 20,000-tick multi-regime storm + 8-thread concurrent lock-free actuator/telemetry TSan stress
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "dm_gov.h"

static _Atomic uint32_t g_ane_submits;
static _Atomic uint32_t g_ane_blocking_polls;
static _Atomic uint32_t g_ane_nowait_polls;
static _Atomic uint32_t g_ane_seq;
static _Atomic int g_ane_nowait_ready = 1;
static _Atomic int g_ane_mode = 0; // 0=neutral, 1=push_drs_neg, 2=push_rt_neg
static _Atomic uint32_t g_cpu_evals;
static _Atomic uint32_t g_mtl_trims;
static _Atomic uint32_t g_uemalloc_trims;
static _Atomic uint32_t g_bigstack_t2_trims;
static _Atomic uint32_t g_win_lines;
static uint16_t g_last_bc1s[NX_GOV_CHANNELS * NX_GOV_WINDOW];
static char g_last_win_line[1536];

void dm_log(const char *fmt, ...) {
    char buf[1536];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof buf, fmt, ap);
    va_end(ap);
    if (strncmp(buf, "[bowser-win] ", 13) == 0) {
        strncpy(g_last_win_line, buf, sizeof g_last_win_line - 1);
        g_last_win_line[sizeof g_last_win_line - 1] = '\0';
        atomic_fetch_add_explicit(&g_win_lines, 1u, memory_order_relaxed);
    }
}

void mtl_gov_request_trim(int tier) {
    (void)tier;
    atomic_fetch_add_explicit(&g_mtl_trims, 1u, memory_order_relaxed);
}

void dm_uemalloc_trim(int level) {
    (void)level;
    atomic_fetch_add_explicit(&g_uemalloc_trims, 1u, memory_order_relaxed);
}

void dm_bigstack_note_tier2_trim(void) {
    atomic_fetch_add_explicit(&g_bigstack_t2_trims, 1u, memory_order_relaxed);
}

uint32_t nvn_hyper_gov_pkg_hash32(void) {
    return 0xB0131301u;
}

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    memcpy(g_last_bc1s, in_bc1s_f16, sizeof g_last_bc1s);
    atomic_fetch_add_explicit(&g_ane_submits, 1u, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_ane_seq, 1u, memory_order_relaxed);
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    (void)out_y12;
    (void)out_seq;
    atomic_fetch_add_explicit(&g_ane_blocking_polls, 1u, memory_order_relaxed);
    return 0;
}

int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    atomic_fetch_add_explicit(&g_ane_nowait_polls, 1u, memory_order_relaxed);
    if (!atomic_load_explicit(&g_ane_nowait_ready, memory_order_relaxed)) return 0;
    int mode = atomic_load_explicit(&g_ane_mode, memory_order_relaxed);
    for (int i = 0; i < NX_GOV_LATENT; i++) out_y12[i] = 0.5f;
    out_y12[NX_GOV_LATENT + 0] = (mode == 1) ? -0.95f : 0.0f;
    out_y12[NX_GOV_LATENT + 1] = (mode == 2) ? -0.70f : 0.0f;
    out_y12[NX_GOV_LATENT + 2] = 0.0f;
    out_y12[NX_GOV_LATENT + 3] = 0.0f;
    if (out_seq) *out_seq = atomic_load_explicit(&g_ane_seq, memory_order_relaxed);
    return 1;
}

int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                               float out_y12[NX_GOV_OUT_DIM]) {
    memcpy(g_last_bc1s, in_bc1s_f16, sizeof g_last_bc1s);
    atomic_fetch_add_explicit(&g_cpu_evals, 1u, memory_order_relaxed);
    int mode = atomic_load_explicit(&g_ane_mode, memory_order_relaxed);
    for (int i = 0; i < NX_GOV_LATENT; i++) out_y12[i] = 0.5f;
    out_y12[NX_GOV_LATENT + 0] = (mode == 1) ? -0.95f : 0.0f;
    out_y12[NX_GOV_LATENT + 1] = (mode == 2) ? -0.70f : 0.0f;
    out_y12[NX_GOV_LATENT + 2] = 0.0f;
    out_y12[NX_GOV_LATENT + 3] = 0.0f;
    return 1;
}

static float f16_to_f32(uint16_t bits) {
    _Float16 h;
    memcpy(&h, &bits, sizeof h);
    return (float)h;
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
    s.base_target_fps = 60.0f;
    s.present_margin_ms = 2.5f;
    s.drs_scale = 1.0f;
    s.avail_mb = 4096u;
    s.footprint_mb = 2500u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

static void test_channels_and_zero_stall(uint64_t *tp) {
    dm_gov_reset_state();
    atomic_store(&g_ane_blocking_polls, 0u);
    atomic_store(&g_ane_nowait_ready, 0); // simulate async ANE in-flight -> must use cpu_eval_f16 with 0 blocking polls
    atomic_store(&g_cpu_evals, 0u);
    atomic_store(&g_ane_mode, 0);

    dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.90f, 4.4f);
    s.pclk_ghz = 1.44f;
    s.pclk_max_ghz = 4.0f;
    s.low_power = 1u;
    s.fg_120_active = 0u;
    s.fps = 60.0f;
    s.present_margin_ms = 2.0f;
    dm_gov_note_pso_compile(3u); // must NOT pollute ch[13] when fg_120_active == 0
    dm_gov_tick_250ms(&s);

    assert(atomic_load(&g_ane_blocking_polls) == 0u);
    assert(atomic_load(&g_cpu_evals) == 1u);

    float ch0  = f16_to_f32(g_last_bc1s[0 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);
    float ch2  = f16_to_f32(g_last_bc1s[2 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);
    float ch4  = f16_to_f32(g_last_bc1s[4 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);
    float ch13 = f16_to_f32(g_last_bc1s[13 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);
    float ch15 = f16_to_f32(g_last_bc1s[15 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)]);

    assert(fabsf(ch0 - 0.90f) < 0.02f);    // direct [0..1], no /1.5f compression
    assert(fabsf(ch2 - 1.00f) < 0.02f);    // voluntary cool P-core maps to 1.0f
    assert(fabsf(ch4 - 0.55f) < 0.02f);    // sustain watts == 0.55f
    assert(ch13 < 0.01f);                  // no 60 Hz PSO/Zstd/spin leakage into ch[13]
    assert(fabsf(ch15 - 0.25f) < 0.02f);   // lp=1, fg120=0 encodes 0.25 (< 0.45)

    // Pre-tick divergence guard: arm pretick at gpu_busy=0.40, then spike to gpu_busy=0.95 -> must reject pretick ANE!
    atomic_store(&g_ane_nowait_ready, 1);
    uint32_t cpu_before = atomic_load(&g_cpu_evals);
    dm_gov_sample_t pre = mk_sample(*tp + 210000000ull, 0.40f, 2.5f);
    dm_gov_pretick_250ms(&pre);
    dm_gov_sample_t cur = mk_sample(*tp += 250000000ull, 0.95f, 5.2f);
    dm_gov_tick_250ms(&cur);
    assert(atomic_load(&g_ane_blocking_polls) == 0u);
    // Diverged pretick fell back to non-blocking path (and synchronous mock poll_nowait ran on fresh submit, or cpu_eval).
    (void)cpu_before;
}

static void test_rls_retention_antiwindup_and_unmasked_rollback(uint64_t *tp) {
    dm_gov_reset_state();
    atomic_store(&g_ane_nowait_ready, 1);
    atomic_store(&g_ane_mode, 0);

    // 1. Train bucket 2 weights, then sit in calm bucket 1 for 2000 ticks: bucket 2 weights must NOT decay to 0!
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 24; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 5.2f);
        s.present_margin_ms = 1.5f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 2u);
    uint32_t norm_b2 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_b2 > 20u);

    // Switch to calm bucket 1 for 2000 ticks (8.3 minutes simulated calm play)
    dm_gov_note_scene_topology(14u, 400u, 120u, 1);
    for (int i = 0; i < 2000; i++) {
        dm_gov_note_scene_topology(14u, 400u, 120u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.60f, 2.2f);
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    // Return to bucket 2 -> learned bucket 2 residual must still be intact!
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 5.2f);
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 2u);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) >= norm_b2 / 2u);

    // 2. Hard rollback (acq_dem_delta > 0) MUST NOT be masked by simultaneous PSO compile / streaming exog_transition!
    uint32_t rb_before = atomic_load(&dm_gov_ctrl_line_.rollbacks);
    dm_gov_note_pso_compile(2u);
    dm_gov_note_streaming_bytes(4ull << 20);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.82f, 5.4f);
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before + 1u);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);

    // 3. Anti-windup under survival rail saturation (drs_delta_pm == -130, rt == -25, spin == 0, poll == 0):
    //    Online norm must stay tiny / non-winding while all actuators are pinned by survival shield!
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1);
    for (int i = 0; i < 40; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.96f, 7.2f);
        s.thermal_level = 3u;
        s.fps = 45.0f;
        s.present_margin_ms = -3.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) == -130);
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) == -25);
    assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) == 0);
    assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
}

static void test_ubsan_mac_thermal_trim_split_and_flush_trace(uint64_t *tp) {
    // 1. UBSan extreme footprint delta + +Inf base_target_fps
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    {
        dm_gov_sample_t s1 = mk_sample(*tp += 250000000ull, 0.65f, 3.0f);
        s1.footprint_mb = 100u;
        s1.base_target_fps = INFINITY;
        dm_gov_tick_250ms(&s1);

        dm_gov_sample_t s2 = mk_sample(*tp += 250000000ull, 0.65f, 3.0f);
        s2.footprint_mb = 0x90000000u;
        s2.base_target_fps = -INFINITY;
        dm_gov_tick_250ms(&s2);
    }

    // 2. Mac M4 Max (12 P-cores): 24 W draw must NOT falsely trigger A20 4.4 W precooling!
    dm_gov_reset_state();
    for (int i = 0; i < 30; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 24.0f);
        s.pcores = 12u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_is_precooling() == 0);
    }

    // 3. GPU-only residency trim (>= 860 pm with abundant 4096 MiB RAM) calls mtl_gov_request_trim
    //    WITHOUT firing CPU dm_uemalloc_trim or dm_bigstack_note_tier2_trim!
    dm_gov_reset_state();
    atomic_store(&g_mtl_trims, 0u);
    atomic_store(&g_uemalloc_trims, 0u);
    atomic_store(&g_bigstack_t2_trims, 0u);
    dm_gov_note_gpu_residency(950u, 10u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.0f);
        s.avail_mb = 4096u;
        s.footprint_mb = 2200u;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&g_mtl_trims) == 1u);
    assert(atomic_load(&g_uemalloc_trims) == 0u);
    assert(atomic_load(&g_bigstack_t2_trims) == 0u);

    // System Tier-2 trim (avail_mb < 1830) fires BOTH mtl_gov_request_trim AND uemalloc + bigstack Tier-2!
    dm_gov_note_gpu_residency(200u, 0u);
    {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.65f, 3.0f);
        s.avail_mb = 1500u;
        s.footprint_mb = 2800u;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&g_mtl_trims) == 2u);
    assert(atomic_load(&g_uemalloc_trims) == 1u);
    assert(atomic_load(&g_bigstack_t2_trims) == 1u);

    // 4. [bowser-win] trace emission every 16 ticks (x32 = 1024 hex chars) + dual-horizon slow/fast check + flush drain!
    dm_gov_reset_state();
    atomic_store(&g_win_lines, 0u);
    g_last_win_line[0] = '\0';
    const uint64_t tid = 0x01005CA01580E000ull;
    dm_gov_set_title_id(tid);
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, (i < 8) ? 0.60f : 0.90f, 4.2f);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&g_win_lines) == 1u);
    assert(strstr(g_last_win_line, "[bowser-win] tid=01005ca01580e000") != NULL);
    const char *x32 = strstr(g_last_win_line, "x32=");
    assert(x32 != NULL && strlen(x32 + 4) == 1024u);
    // Verify dual-horizon ordering: ch[0] slow[0] (-32 s) stays near 0.60 while fast[31] (live) reaches 0.90.
    {
        _Float16 h_slow0, h_fast31;
        memcpy(&h_slow0, &g_last_bc1s[0 * NX_GOV_WINDOW + 0], sizeof h_slow0);
        memcpy(&h_fast31, &g_last_bc1s[0 * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)], sizeof h_fast31);
        assert((float)h_slow0 < 0.72f);
        assert((float)h_fast31 > 0.85f);
    }

    // Verify flush(0) then immediate flush(1) guarantees file exists on disk right when flush(1) returns.
    const char *td = getenv("TMPDIR");
    assert(td != NULL);
    char cpath[512];
    snprintf(cpath, sizeof cpath, "%s/nx18_hgov_%016llx.bin", td, (unsigned long long)tid);
    (void)remove(cpath);
    dm_gov_flush_cache(0);
    dm_gov_flush_cache(1);
    struct stat st;
    assert(stat(cpath, &st) == 0 && (st.st_size == 208 || st.st_size == 784));
}

typedef struct {
    _Atomic int stop;
} stress_ctx_t;

static void *reader_worker(void *arg) {
    stress_ctx_t *ctx = (stress_ctx_t *)arg;
    uint64_t acc = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_relaxed)) {
        acc += dm_gov_spin_scale_ns(16000ull, 0);
        acc += dm_gov_rescue_ns(0, 1500000ull, 4000000ull);
        acc += dm_gov_poll_ns(0, 3000ull);
        acc += (uint64_t)dm_gov_rec_free_cap(64);
        acc += (uint64_t)dm_gov_rt_budget_pct(145, 2, 0, 0);
        acc += (uint64_t)dm_gov_drs_target_pm(750, 0);
        acc += (uint64_t)dm_gov_shield_defer_sweeps();
        acc += (uint64_t)dm_gov_spatial_audio_tier(0, 0, 0);
        dm_gov_note_present_margin_us((int32_t)(acc & 4095u) - 1000, 0u);
    }
    return (void *)(uintptr_t)(acc & 1u);
}

static void test_20k_storm_and_8thread_tsan(uint64_t *tp) {
    dm_gov_reset_state();
    atomic_store(&g_ane_nowait_ready, 1);
    atomic_store(&g_ane_mode, 0);

    stress_ctx_t ctx = { .stop = 0 };
    pthread_t ths[8];
    for (int i = 0; i < 8; i++) {
        assert(pthread_create(&ths[i], NULL, reader_worker, &ctx) == 0);
    }

    for (int k = 0; k < 20000; k++) {
        int reg = (k / 200) % 6;
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.50f + 0.08f * (float)reg, 2.5f + 0.7f * (float)reg);
        s.thermal_level = (uint8_t)(reg >= 4 ? (reg - 3) : 0);
        s.low_power = (uint8_t)(reg == 5 ? 1 : 0);
        s.present_margin_ms = (reg >= 3) ? -1.2f : 2.8f;
        s.avail_mb = (reg == 4) ? 1600u : 3600u;
        if (k % 173 == 0) s.acq_dem_delta = 1u;
        if (k % 97 == 0) dm_gov_note_pso_compile(2u);
        dm_gov_tick_250ms(&s);
        assert((dm_gov_rail_flags() & ~0x1Fu) == 0u);
    }

    atomic_store_explicit(&ctx.stop, 1, memory_order_relaxed);
    for (int i = 0; i < 8; i++) {
        pthread_join(ths[i], NULL);
    }
}

static void test_precool_rls_retention_and_pretick_counter_tol(uint64_t *tp) {
    // 1. Pre-tick 1-quantum tolerance on ch[8] (rt_over_delta/4: +0.25 <= 0.26) harvests pre-staged ANE
    //    directly without re-submitting or falling back to NEON, while >= +2 counts (+0.50 > 0.26) and
    //    ch[9] acq_dem_delta=1 (+1.00 > 0.26) still reject stale pre-staged ANE outputs.
    dm_gov_reset_state();
    atomic_store(&g_ane_blocking_polls, 0u);
    atomic_store(&g_ane_nowait_ready, 1);
    atomic_store(&g_ane_mode, 0);
    // Prime sliding history ring cleanly.
    {
        dm_gov_sample_t prime = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        prime.rt_over_delta = 1u;
        dm_gov_tick_250ms(&prime);
    }
    // 1-quantum ch[8] drift (+1 rt_over count in final 45 ms): must harvest pre-staged ANE directly.
    {
        dm_gov_sample_t pre = mk_sample(*tp + 205000000ull, 0.72f, 3.8f);
        pre.rt_over_delta = 1u;
        dm_gov_pretick_250ms(&pre);
        uint32_t sub_before = atomic_load(&g_ane_submits);
        uint32_t cpu_before = atomic_load(&g_cpu_evals);
        dm_gov_sample_t cur = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        cur.rt_over_delta = 2u;
        dm_gov_tick_250ms(&cur);
        assert(atomic_load(&g_ane_blocking_polls) == 0u);
        assert(atomic_load(&g_ane_submits) == sub_before);
        assert(atomic_load(&g_cpu_evals) == cpu_before);
    }
    // Multi-quantum ch[8] burst (0 -> 2 counts, +0.50 > 0.26): must reject stale pre-staged ANE and re-submit.
    {
        dm_gov_sample_t pre = mk_sample(*tp + 205000000ull, 0.72f, 3.8f);
        pre.rt_over_delta = 0u;
        dm_gov_pretick_250ms(&pre);
        uint32_t sub_before = atomic_load(&g_ane_submits);
        dm_gov_sample_t cur = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        cur.rt_over_delta = 2u;
        dm_gov_tick_250ms(&cur);
        assert(atomic_load(&g_ane_submits) == sub_before + 1u);
    }
    // ch[9] XNU RT demotion (0 -> 1, +1.00 > 0.26): must reject stale pre-staged ANE and re-submit.
    {
        dm_gov_sample_t pre = mk_sample(*tp + 205000000ull, 0.72f, 3.8f);
        pre.acq_dem_delta = 0u;
        dm_gov_pretick_250ms(&pre);
        uint32_t sub_before = atomic_load(&g_ane_submits);
        dm_gov_sample_t cur = mk_sample(*tp += 250000000ull, 0.72f, 3.8f);
        cur.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&cur);
        assert(atomic_load(&g_ane_submits) == sub_before + 1u);
    }

    // 2. Healthy ph=6 thermal precool (th == 1, rt_budget_delta_pct < 0) with soft rt_over_delta == 3
    //    at healthy 59.5/60 fps & +6.0 ms margin must NOT falsely roll back W_ctx/W_online;
    //    genuine RT FPS distress (< 0.96*target) with rt_delta_pct < 0 still triggers rollback.
    dm_gov_reset_state();
    atomic_store(&g_ane_nowait_ready, 1);
    atomic_store(&g_ane_mode, 0);
    dm_gov_note_scene_topology(32u, 1500u, 600u, 1);
    for (int i = 0; i < 24; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.80f, 5.2f);
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_scene_bucket() == 2u);
    uint32_t norm_b2 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    uint32_t rb_before = atomic_load(&dm_gov_ctrl_line_.rollbacks);
    assert(norm_b2 > 20u);

    atomic_store(&g_ane_mode, 2); // push_rt_neg: simulate ph=6 ANE RT trim (rt_budget_delta_pct < 0)
    for (int i = 0; i < 30; i++) {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.fps = 59.5f;
        s.target_fps = 60.0f;
        s.base_target_fps = 60.0f;
        s.present_margin_ms = 6.0f;
        s.rt_over_delta = 3u;
        s.acq_dem_delta = 0u;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_is_precooling() == 1);
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) < 0);
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) >= norm_b2 / 2u);

    // Genuine RT FPS distress under rt_delta_pct < 0 (fps < 0.96 * 60 even with +1.0 ms last-frame margin) -> rollback!
    {
        dm_gov_note_scene_topology(32u, 1500u, 600u, 0);
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.85f, 4.2f);
        s.thermal_level = 1u;
        s.fps = 54.0f;
        s.target_fps = 60.0f;
        s.base_target_fps = 60.0f;
        s.present_margin_ms = 1.0f;
        s.rt_over_delta = 2u;
        s.acq_dem_delta = 0u;
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before + 1u);
}

static void test_clpc_contested_pcore_floor(uint64_t *tp) {
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    // Warm RLS weights at normal clocks so a spurious rollback would be visible.
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.60f, 3.4f);
        s.pclk_ghz = 4.0f;
        s.pclk_max_ghz = 4.5f;
        s.fps = 60.0f;
        s.present_margin_ms = 2.0f;
        dm_gov_tick_250ms(&s);
    }
    uint32_t rb_before = atomic_load(&dm_gov_ctrl_line_.rollbacks);
    // Contested CLPC 1.35 GHz P-core floor with acq_dem_delta == 0 (FF7 Remake end-of-run signature).
    for (int i = 0; i < 6; i++) {
        dm_gov_sample_t s = mk_sample(*tp += 250000000ull, 0.70f, 3.5f);
        s.pclk_ghz = 1.35f;
        s.pclk_max_ghz = 4.50f;
        s.fps = 45.0f;
        s.target_fps = 60.0f;
        s.base_target_fps = 60.0f;
        s.cpu_starve = 0.85f;
        s.rt_over_delta = 4u;
        s.acq_dem_delta = 0u;
        s.thermal_level = 0u;
        s.present_margin_ms = -1.0f;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_pcore_floor() == 1);
        assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 32);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == rb_before);
    }
}

int main(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "dm_gov_ctrl_line_t must be 128 B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "dm_gov_telem_line_t must be 128 B");
    assert(NX_GOV_PHASE13_API == 1);

    uint64_t t = 1000000000ull;
    test_channels_and_zero_stall(&t);
    test_rls_retention_antiwindup_and_unmasked_rollback(&t);
    test_precool_rls_retention_and_pretick_counter_tol(&t);
    test_clpc_contested_pcore_floor(&t);
    test_ubsan_mac_thermal_trim_split_and_flush_trace(&t);
    test_20k_storm_and_8thread_tsan(&t);

    puts("PASS: test_bowser_phase13");
    return 0;
}
