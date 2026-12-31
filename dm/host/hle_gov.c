// Platform-wide Safety-Shielded ANE / Core AI Hyper-Governor Runtime (Wave 54).
// 4 Hz (250 ms) telemetry ingestion, 16-step BC1S FP16 ring buffer, zero-Hz cold bypass,
// async CoreML ANE inference with C FP16 mirror and analytical physics fallback,
// < 2 us online per-title regularized RLS residual head with instant rollback shield,
// deterministic safety shield + asymmetric slew-rate clamps, and proactive non-blocking trim.
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"

#include <limits.h>
#include <math.h>
#include <stddef.h>
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__)
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <os/lock.h>
#include <unistd.h>
#elif !defined(_WIN32)
#include <pthread.h>
#include <unistd.h>
#endif

// Weak external hooks with Mach-O-safe no-op fallbacks (overridden at link time by strong
// definitions in hle_fs.c, hle_svc.c, nvn_hyper_gov.m, and nvn_mtl.m in full host/iOS builds).
extern void dm_fs_memory_pressure(int level) __attribute__((weak));
extern uint64_t dm_guest_file_trim(void) __attribute__((weak));
__attribute__((weak)) void dm_fs_memory_pressure(int level) { (void)level; }
__attribute__((weak)) uint64_t dm_guest_file_trim(void) { return 0u; }
__attribute__((weak)) int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    return 0;
}
__attribute__((weak)) int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    (void)out_y12;
    (void)out_seq;
    return 0;
}
__attribute__((weak)) int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    return nvn_hyper_gov_ane_poll ? nvn_hyper_gov_ane_poll(out_y12, out_seq) : 0;
}
__attribute__((weak)) int nvn_hyper_gov_ane_is_rail_warm(void) { return 0; }
__attribute__((weak)) int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                                                     float out_y12[NX_GOV_OUT_DIM]) {
    (void)in_bc1s_f16;
    (void)out_y12;
    return 0;
}
__attribute__((weak)) uint32_t nvn_hyper_gov_pkg_hash32(void) { return 0u; }
__attribute__((weak)) void nvn_hyper_gov_trim(int level) { (void)level; }
__attribute__((weak)) void mtl_gov_request_trim(int tier) { (void)tier; }
__attribute__((weak)) void dm_uemalloc_trim(int level) { (void)level; }
__attribute__((weak)) void dm_movie_memory_pressure(int level) { (void)level; }
__attribute__((weak)) uint64_t dm_guest_file_trim_urgent(int urgent) {
    (void)urgent;
    return dm_guest_file_trim ? dm_guest_file_trim() : 0u;
}
extern void dm_bigstack_note_tier2_trim(void) __attribute__((weak));
__attribute__((weak)) void dm_bigstack_note_tier2_trim(void) {}
__attribute__((weak, format(printf, 1, 2))) void dm_log(const char *fmt, ...) { (void)fmt; }

enum {
    NX_GOV_COLD_TICKS_REQ     = 8,
    NX_GOV_DRS_UP_COOL_REQ    = 4,
    NX_GOV_ONLINE_PAUSE_TICKS = 16,
    NX_GOV_SAVE_INTERVAL      = 120,
    NX_GOV_ELIG_DEPTH         = 2,
    NX_GOV_PHI_DIM            = NX_GOV_LATENT + 1,
    NX_GOV_CACHE_MAGIC        = 0x4748584Eu,
    NX_GOV_CACHE_VERSION_V1   = 1u,
    NX_GOV_CACHE_VERSION      = 2u,
    NX_GOV_CACHE_VERSION_V3   = 3u,
    NX_GOV_AUDIO_RELIEF_TICKS = 8,
    NX_GOV_RESCUE_NOMINAL_NS  = 1500000,
    NX_GOV_RESCUE_HOT_NS      = 4000000,
    NX_GOV_RESCUE_SURVIVAL_NS = 4500000,
    NX_GOV_RESCUE_MIN_NS      = 900000,
    NX_GOV_RESCUE_TIGHT_NS    = 950000,
};

#define NX_GOV_TRIM_COOLDOWN_NS UINT64_C(5000000000)
#define NX_GOV_CACHE_NORM_EPOCH 0x42503133u /* BP13 normalized feature epoch */

typedef struct gov_cache_blob_v1 {
    uint32_t magic;
    uint32_t version;
    uint32_t pkg_hash32;
    uint32_t reserved;
    uint64_t title_id;
    float    W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    uint32_t crc32;
    uint32_t pad;
} gov_cache_blob_v1_t;

typedef struct gov_cache_blob {
    uint32_t magic;
    uint32_t version;
    uint32_t pkg_hash32;
    uint32_t reserved;
    uint64_t title_id;
    float    W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    float    P_diag[NX_GOV_PHI_DIM];
    uint32_t crc32;
} gov_cache_blob_t;

typedef struct gov_cache_blob_v3 {
    uint32_t magic;
    uint32_t version;
    uint32_t pkg_hash32;
    uint32_t reserved;
    uint64_t title_id;
    float    W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    float    P_diag[NX_GOV_PHI_DIM];
    float    W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    uint32_t crc32;
} gov_cache_blob_v3_t;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(gov_cache_blob_t) < 256, "per-title online cache blob must be < 256 B");
_Static_assert(sizeof(gov_cache_blob_t) == 208, "v2 cache blob must be 208 B");
_Static_assert(sizeof(gov_cache_blob_v1_t) == 176, "v1 cache blob must remain 176 B");
_Static_assert(sizeof(gov_cache_blob_v3_t) == 784, "v3 cache blob must be 784 B");
#endif

typedef struct gov_async_io {
    uint64_t title_id;
    uint32_t title_gen;
    uint32_t pkg_hash32;
    uint32_t save_id;
    uint32_t has_ctx;
    float    W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    float    P_diag[NX_GOV_PHI_DIM];
    float    W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
} gov_async_io_t;

// Single static state container (zero unpadded top-level atomic/lock globals for line128 --audit-shared).
static struct gov_state {
#if defined(__APPLE__)
    os_unfair_lock  lock;
#elif !defined(_WIN32)
    pthread_mutex_t lock;
#else
    int             lock;
#endif
    uint16_t hist[NX_GOV_CHANNELS][NX_GOV_FAST_WIN];
    uint16_t hist_slow[NX_GOV_CHANNELS][NX_GOV_SLOW_WIN];
    float    slow_ema[NX_GOV_CHANNELS];
    uint32_t hist_head;
    uint32_t slow_head;
    uint32_t slow_subtick;
    uint32_t hist_primed;
    uint32_t prev_footprint_mb;
    uint32_t prev_audio_underruns;
    uint32_t audio_relief_ticks;

    uint32_t cold_ticks;
    uint32_t drs_up_cool_ticks;
    uint32_t in_cold_sleep;
    uint32_t last_ane_seq;

    // Online diagonal-covariance RLS residual head W_online[4][9], P_diag[9], and 2-tick eligibility ring.
    float    W_online[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    float    P_diag[NX_GOV_PHI_DIM];
    uint32_t rls_init;
    float    elig_z[NX_GOV_ELIG_DEPTH][NX_GOV_LATENT];
    float    elig_du[NX_GOV_ELIG_DEPTH][NX_GOV_ACTIONS];
    uint8_t  elig_valid[NX_GOV_ELIG_DEPTH];
    uint32_t elig_pos;
    float    reward_ema;
    uint32_t reward_ema_init;
    uint32_t online_pause_ticks;

    // Per-title persistence state.
    uint64_t title_id;
    uint32_t title_gen;
    uint32_t w_dirty;
    uint32_t ticks_since_save;
    uint32_t save_seq;

    // Slew-rate filtered actuator state.
    int32_t  drs_delta_pm;
    int32_t  rt_delta_pct;
    int32_t  spin_q8;
    int32_t  poll_ns;
    int32_t  rescue_ns;
    int32_t  slew_init;

    // Diagnostics & trim throttling.
    uint64_t last_trim_ns;
    uint32_t trim_epoch;
    uint32_t rollbacks;
    uint32_t evals;
    uint32_t cold_evals;
    uint32_t ane_evals;
    uint32_t cpu_evals;
    uint32_t trims_fired;
    uint32_t pub_seq;

    // Traversal / shader-compile Hitch Shield state (Wave 56).
    uint32_t prev_pso_compiles;
    uint32_t prev_upload_kb;
    uint32_t prev_zstd_reads;
    uint32_t prev_zstd_kb;
    uint32_t burst_hold;
    uint32_t defer_streak;
    uint32_t shield_active_prev;
    uint32_t shields_fired;
    uint32_t heartbeats;

    // Phase 5 timing, escalation, sticky OS pressure, and lifecycle pause state (Wave 58).
    uint64_t prev_tick_ns;
    uint32_t last_trim_tier;
    uint32_t os_mp_hold_ticks;
    uint32_t lifecycle_paused;

    // Phase 6: Predictive Pre-Ramp, Scene Topology RLS Buckets, and Thermal Pre-Cooling (Wave 59).
    uint32_t pre_ramps;
    uint32_t pre_ramp_active_prev;
    uint32_t pre_ramp_cooldown;

    float    W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
    uint32_t active_bucket;
    uint32_t bucket_cand;
    uint32_t bucket_dwell;
    uint32_t elig_bucket[NX_GOV_ELIG_DEPTH];

    float    q_excess_j;
    float    dvfs_fast;
    float    dvfs_slow;
    float    pclk_fast;
    float    pclk_slow;
    uint32_t ema_init;
    uint32_t precool_active;
    uint32_t precool_hi_streak;
    uint32_t precool_lo_streak;

    // Phase 7: Lead-frame ANE pre-stage, causal RLS isolation, and transition cooldown (Wave 60).
    uint64_t pretick_ns;
    uint32_t pretick_armed;
    uint32_t focus_cooldown_ticks;
    uint32_t fps_drop_streak;
    uint32_t prev_restrictive;

    // Phase 8: Auto-HDR hysteresis, 1 Hz steady ANE downshift, and ProMotion VRR cadence (Wave 61).
    uint32_t ah_late_streak;
    uint32_t ah_clear_streak;
    uint32_t ah_step_aside_held;
    uint8_t  ah_ane_miss_streak;
    float    prev_u[NX_GOV_ACTIONS];
    float    prev_ch[NX_GOV_CHANNELS];
    float    cached_y12[NX_GOV_OUT_DIM];
    uint32_t prev_u_valid;
    uint32_t prev_ch_valid;
    uint32_t cached_y12_valid;
    uint32_t cached_y12_ane;
    uint32_t steady_ticks;
    uint32_t steady_phase;
    uint32_t vrr_hi_streak;
    uint32_t vrr_lo_streak;
    uint32_t vrr_target_hz;

    // Phase 9: Non-DRS Dynamic Host Scale (1.50x <-> 1.25x <-> 1.00x) (Wave 62).
    uint8_t  host_scale_step;
    uint8_t  host_scale_down_streak;
    uint8_t  host_scale_up_streak;
    uint8_t  host_scale_exog_ticks;
    uint64_t last_host_scale_ns;

    // Phase 11: GPU MTLResidencySet Working-Set Governance (Wave 64).
    uint32_t gpu_res_trims;
    uint32_t gpu_res_cooldown_ticks;
    uint32_t gpu_res_last_tier;
    uint32_t clock_kick_hold_ticks;

    // Phase 13: Eligibility timestamps, pretick parity, demotion/VRR holdoffs, and [bowser-win] trace.
    uint64_t elig_ts_ns[NX_GOV_ELIG_DEPTH];
    float    pretick_ch[NX_GOV_CHANNELS];
    uint32_t dem_holdoff_ticks;
    uint8_t  vrr_exog_ticks;
    uint32_t win_log_ticks;
} g_gov
#if defined(__APPLE__)
    = { .lock = OS_UNFAIR_LOCK_INIT };
#elif !defined(_WIN32)
    = { .lock = PTHREAD_MUTEX_INITIALIZER };
#else
    = { 0 };
#endif

static _Thread_local int t_gov_in_heartbeat;

static inline void gov_lock(void) {
#if defined(__APPLE__)
    os_unfair_lock_lock(&g_gov.lock);
#elif !defined(_WIN32)
    pthread_mutex_lock(&g_gov.lock);
#endif
}

static inline void gov_unlock(void) {
#if defined(__APPLE__)
    os_unfair_lock_unlock(&g_gov.lock);
#elif !defined(_WIN32)
    pthread_mutex_unlock(&g_gov.lock);
#endif
}

static inline float gov_san(float x, float def) {
    return isfinite(x) ? x : def;
}

static inline float gov_clampf(float x, float lo, float hi) {
    if (!isfinite(x)) return lo;
    return x < lo ? lo : (x > hi ? hi : x);
}

static inline int32_t gov_clampi(int32_t x, int32_t lo, int32_t hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}

// IEEE-754 binary32 -> binary16 (round-to-nearest-even, finite clamped).
static inline uint16_t gov_f32_to_f16(float x) {
    if (!isfinite(x)) x = 0.0f;
    if (x > 65504.0f) x = 65504.0f;
    if (x < -65504.0f) x = -65504.0f;
#if defined(__aarch64__) && defined(__FLT16_MANT_DIG__)
    _Float16 h = (_Float16)x;
    uint16_t bits = 0u;
    memcpy(&bits, &h, sizeof bits);
    return bits;
#else
    uint32_t u = 0u;
    memcpy(&u, &x, sizeof u);
    uint32_t sign = (u >> 16) & 0x8000u;
    uint32_t exp  = (u >> 23) & 0xFFu;
    uint32_t mant = u & 0x7FFFFFu;
    if (exp == 0u) return (uint16_t)sign;
    int32_t hexp = (int32_t)exp - 127 + 15;
    if (hexp >= 31) return (uint16_t)(sign | 0x7BFFu);
    if (hexp <= 0) {
        if (hexp < -10) return (uint16_t)sign;
        uint32_t m = mant | 0x800000u;
        int shift = 14 - hexp;
        uint32_t half_bit = UINT32_C(1) << (shift - 1);
        uint32_t rem = m & ((UINT32_C(1) << shift) - 1u);
        uint32_t q = m >> shift;
        if (rem > half_bit || (rem == half_bit && (q & 1u))) q++;
        return (uint16_t)(sign | q);
    }
    uint32_t rem = mant & 0x1FFFu;
    uint32_t q = mant >> 13;
    if (rem > 0x1000u || (rem == 0x1000u && (q & 1u))) {
        q++;
        if (q == 0x400u) {
            q = 0u;
            hexp++;
            if (hexp >= 31) return (uint16_t)(sign | 0x7BFFu);
        }
    }
    return (uint16_t)(sign | ((uint32_t)hexp << 10) | q);
#endif
}

static inline float gov_f16_to_f32(uint16_t bits) {
#if defined(__FLT16_MANT_DIG__)
    _Float16 h;
    memcpy(&h, &bits, sizeof h);
    float f = (float)h;
    return isfinite(f) ? f : 0.0f;
#else
    uint32_t s = (uint32_t)(bits & 0x8000u) << 16;
    uint32_t e = (bits >> 10) & 0x1fu;
    uint32_t m = bits & 0x03ffu;
    if (e == 31u) return 0.0f;
    if (e == 0u) {
        if (m == 0u) return 0.0f;
        float fm = (float)m * (1.0f / 16777216.0f);
        return s ? -fm : fm;
    }
    uint32_t v = s | ((e + 112u) << 23) | (m << 13);
    float f = 0.0f;
    memcpy(&f, &v, sizeof f);
    return isfinite(f) ? f : 0.0f;
#endif
}

static uint32_t gov_crc32(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint32_t crc = 0xFFFFFFFFu;
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    size_t i = 0;
    for (; i + 8u <= len; i += 8u) {
        uint64_t v = 0u;
        memcpy(&v, p + i, sizeof v);
        crc = __crc32d(crc, v);
    }
    for (; i + 4u <= len; i += 4u) {
        uint32_t v = 0u;
        memcpy(&v, p + i, sizeof v);
        crc = __crc32w(crc, v);
    }
    for (; i < len; i++) {
        crc = __crc32b(crc, p[i]);
    }
#else
    for (size_t i = 0; i < len; i++) {
        crc ^= (uint32_t)p[i];
        for (int b = 0; b < 8; b++) {
            uint32_t mask = (uint32_t)-(int32_t)(crc & 1u);
            crc = (crc >> 1) ^ (0xEDB88320u & mask);
        }
    }
#endif
    return ~crc;
}

static float gov_w_norm(const float W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM]) {
    float s = 0.0f;
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
            float v = W[i][j];
            s += v * v;
        }
    }
    return sqrtf(s);
}

static float gov_w_pair_norm(const float Wa[NX_GOV_ACTIONS][NX_GOV_PHI_DIM],
                             const float Wb[NX_GOV_ACTIONS][NX_GOV_PHI_DIM]) {
    float s = 0.0f;
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
            float v = Wa[i][j] + Wb[i][j];
            s += v * v;
        }
    }
    return sqrtf(s);
}

// Exact quadratic root projection of W_c so ||W_base + alpha * W_c||_F <= max_r (assumes ||W_base||_F <= max_r).
static void gov_project_ctx_ball(const float W_base[NX_GOV_ACTIONS][NX_GOV_PHI_DIM],
                                 float W_c[NX_GOV_ACTIONS][NX_GOV_PHI_DIM],
                                 float max_r) {
    float a = 0.0f, b = 0.0f, c = 0.0f;
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
            float wb = W_base[i][j];
            float wc = W_c[i][j];
            a += wc * wc;
            b += wb * wc;
            c += wb * wb;
        }
    }
    float max_r2 = max_r * max_r;
    if (c + 2.0f * b + a <= max_r2 || a <= 1e-12f) return;
    float disc = b * b - a * (c - max_r2);
    float alpha = (disc > 0.0f) ? ((-b + sqrtf(disc)) / a) : 0.0f;
    alpha = gov_clampf(alpha, 0.0f, 1.0f);
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
            W_c[i][j] *= alpha;
        }
    }
}

static inline void gov_reset_pdiag(void) {
    for (int j = 0; j < NX_GOV_PHI_DIM; j++) g_gov.P_diag[j] = 1.0f;
    g_gov.rls_init = 1u;
}

static uint32_t gov_pkg_hash(void) {
    return nvn_hyper_gov_pkg_hash32 ? nvn_hyper_gov_pkg_hash32() : 0u;
}

static void gov_cache_path(uint64_t tid, char *buf, size_t cap) {
    const char *td = getenv("TMPDIR");
    const char *dir = NULL;
#if defined(__APPLE__) && TARGET_OS_IPHONE
    int is_default_tmp = (!td || !*td);
    if (!is_default_tmp) {
        size_t len = strlen(td);
        while (len > 1u && td[len - 1u] == '/') len--;
        if (len >= 4u && memcmp(td + len - 4u, "/tmp", 4u) == 0) is_default_tmp = 1;
    }
    if (is_default_tmp) {
        const char *home = getenv("HOME");
        if (home && *home) {
            size_t hlen = strlen(home);
            const char *hsep = (hlen > 0u && home[hlen - 1u] == '/') ? "" : "/";
            snprintf(buf, cap, "%s%sLibrary/Caches/nx18_hgov_%016llx.bin",
                     home, hsep, (unsigned long long)tid);
            return;
        }
        dir = (td && *td) ? td : "/tmp";
    } else {
        dir = td;
    }
#else
    if (td && *td) {
        dir = td;
    } else {
        const char *home = getenv("HOME");
        if (home && *home) {
            size_t hlen = strlen(home);
            const char *hsep = (hlen > 0u && home[hlen - 1u] == '/') ? "" : "/";
            snprintf(buf, cap, "%s%sLibrary/Caches/nx18_hgov_%016llx.bin",
                     home, hsep, (unsigned long long)tid);
            return;
        }
        dir = "/tmp";
    }
#endif
    size_t len = strlen(dir);
    const char *sep = (len > 0u && dir[len - 1u] == '/') ? "" : "/";
    snprintf(buf, cap, "%s%snx18_hgov_%016llx.bin", dir, sep, (unsigned long long)tid);
}

static inline float gov_sustain_watts(uint8_t pcores) {
    if (pcores > 0u && pcores <= 2u) return 4.4f;   // A20 / A20 Pro handheld
    if (pcores <= 4u) return 12.0f;                 // M3+ iPad / MacBook Air
    if (pcores <= 10u) return 28.0f;                // M-series Pro
    return 42.0f;                                   // M-series Max / Ultra
}

static inline float gov_effective_watts(uint8_t pcores, float soc_watts, float gpu_busy, float gpu_dvfs_eff) {
    float eff = soc_watts;
    if (pcores > 0u && pcores <= 2u && soc_watts > 0.0f && soc_watts < 2.8f && gpu_busy > 0.5f) {
        float gpu_syn_w = gov_clampf((gpu_busy - 0.5f) * 2.4f +
                                     fmaxf(0.0f, gpu_dvfs_eff - 1.0f) * 0.8f, 0.0f, 2.2f);
        eff = soc_watts + gpu_syn_w;
    }
    return eff;
}

static uint32_t gov_has_nonzero_ctx(const float W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM]) {
    for (int b = 0; b < 4; b++) {
        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                if (fabsf(W_ctx[b][i][j]) > 1e-7f) return 1u;
            }
        }
    }
    return 0u;
}

static void gov_fill_save_req_locked(gov_async_io_t *req, uint64_t tid, uint32_t pkg_hash) {
    req->title_id = tid;
    req->pkg_hash32 = pkg_hash;
    req->save_id = ++g_gov.save_seq;
    memcpy(req->W, g_gov.W_online, sizeof req->W);
    memcpy(req->P_diag, g_gov.P_diag, sizeof req->P_diag);
    memcpy(req->W_ctx, g_gov.W_ctx, sizeof req->W_ctx);
    req->has_ctx = gov_has_nonzero_ctx(g_gov.W_ctx);
}

static void gov_cache_save_worker(void *ctx) {
    gov_async_io_t *req = (gov_async_io_t *)ctx;
    if (!req) return;
    if (req->title_id != 0u) {
        char path[512];
        char tmp_path[560];
        gov_cache_path(req->title_id, path, sizeof path);
        snprintf(tmp_path, sizeof tmp_path, "%s.%u.tmp", path, req->save_id);
        FILE *f = fopen(tmp_path, "wb");
        if (f) {
            int ok = 0;
            if (req->has_ctx) {
                gov_cache_blob_v3_t blob3;
                memset(&blob3, 0, sizeof blob3);
                blob3.magic = NX_GOV_CACHE_MAGIC;
                blob3.version = NX_GOV_CACHE_VERSION_V3;
                blob3.pkg_hash32 = req->pkg_hash32;
                blob3.reserved = NX_GOV_CACHE_NORM_EPOCH;
                blob3.title_id = req->title_id;
                memcpy(blob3.W, req->W, sizeof blob3.W);
                memcpy(blob3.P_diag, req->P_diag, sizeof blob3.P_diag);
                memcpy(blob3.W_ctx, req->W_ctx, sizeof blob3.W_ctx);
                blob3.crc32 = gov_crc32(&blob3, offsetof(gov_cache_blob_v3_t, crc32));
                size_t nw = fwrite(&blob3, 1, sizeof blob3, f);
                ok = (nw == sizeof blob3) && (fflush(f) == 0);
            } else {
                gov_cache_blob_t blob;
                memset(&blob, 0, sizeof blob);
                blob.magic = NX_GOV_CACHE_MAGIC;
                blob.version = NX_GOV_CACHE_VERSION;
                blob.pkg_hash32 = req->pkg_hash32;
                blob.reserved = NX_GOV_CACHE_NORM_EPOCH;
                blob.title_id = req->title_id;
                memcpy(blob.W, req->W, sizeof blob.W);
                memcpy(blob.P_diag, req->P_diag, sizeof blob.P_diag);
                blob.crc32 = gov_crc32(&blob, offsetof(gov_cache_blob_t, crc32));
                size_t nw = fwrite(&blob, 1, sizeof blob, f);
                ok = (nw == sizeof blob) && (fflush(f) == 0);
            }
            if (fclose(f) != 0) ok = 0;
            if (ok) {
                if (rename(tmp_path, path) != 0) (void)remove(tmp_path);
            } else {
                (void)remove(tmp_path);
            }
        }
    }
    free(req);
}

static void gov_cache_load_worker(void *ctx) {
    gov_async_io_t *req = (gov_async_io_t *)ctx;
    if (!req) return;
    if (req->title_id != 0u) {
        char path[512];
        gov_cache_path(req->title_id, path, sizeof path);
        FILE *f = fopen(path, "rb");
        if (f) {
            uint8_t raw[sizeof(gov_cache_blob_v3_t) + 1u];
            size_t nr = fread(raw, 1, sizeof raw, f);
            fclose(f);
            float loaded_W[NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
            float loaded_P[NX_GOV_PHI_DIM];
            float loaded_W_ctx[4][NX_GOV_ACTIONS][NX_GOV_PHI_DIM];
            memset(loaded_W_ctx, 0, sizeof loaded_W_ctx);
            int valid = 0;

            if (nr == sizeof(gov_cache_blob_v3_t)) {
                gov_cache_blob_v3_t blob3;
                memcpy(&blob3, raw, sizeof blob3);
                if (blob3.magic == NX_GOV_CACHE_MAGIC &&
                    blob3.version == NX_GOV_CACHE_VERSION_V3 &&
                    blob3.pkg_hash32 == req->pkg_hash32 &&
                    blob3.reserved == NX_GOV_CACHE_NORM_EPOCH &&
                    blob3.title_id == req->title_id &&
                    blob3.crc32 == gov_crc32(&blob3, offsetof(gov_cache_blob_v3_t, crc32))) {
                    valid = 1;
                    for (int i = 0; i < NX_GOV_ACTIONS && valid; i++) {
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float v = blob3.W[i][j];
                            if (!isfinite(v) || fabsf(v) > 0.3501f) { valid = 0; break; }
                            loaded_W[i][j] = gov_clampf(v, -0.35f, 0.35f);
                        }
                    }
                    for (int j = 0; j < NX_GOV_PHI_DIM && valid; j++) {
                        float pv = blob3.P_diag[j];
                        if (!isfinite(pv) || pv < 0.049f || pv > 4.001f) { valid = 0; break; }
                        loaded_P[j] = gov_clampf(pv, 0.15f, 4.0f);
                    }
                    for (int b = 0; b < 4 && valid; b++) {
                        for (int i = 0; i < NX_GOV_ACTIONS && valid; i++) {
                            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                float v = blob3.W_ctx[b][i][j];
                                if (!isfinite(v) || fabsf(v) > 0.3501f) { valid = 0; break; }
                                loaded_W_ctx[b][i][j] = gov_clampf(v, -0.35f, 0.35f);
                            }
                        }
                    }
                }
            } else if (nr == sizeof(gov_cache_blob_t)) {
                gov_cache_blob_t blob;
                memcpy(&blob, raw, sizeof blob);
                if (blob.magic == NX_GOV_CACHE_MAGIC &&
                    blob.version == NX_GOV_CACHE_VERSION &&
                    blob.pkg_hash32 == req->pkg_hash32 &&
                    blob.reserved == NX_GOV_CACHE_NORM_EPOCH &&
                    blob.title_id == req->title_id &&
                    blob.crc32 == gov_crc32(&blob, offsetof(gov_cache_blob_t, crc32))) {
                    valid = 1;
                    for (int i = 0; i < NX_GOV_ACTIONS && valid; i++) {
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float v = blob.W[i][j];
                            if (!isfinite(v) || fabsf(v) > 0.3501f) { valid = 0; break; }
                            loaded_W[i][j] = gov_clampf(v, -0.35f, 0.35f);
                        }
                    }
                    for (int j = 0; j < NX_GOV_PHI_DIM && valid; j++) {
                        float pv = blob.P_diag[j];
                        if (!isfinite(pv) || pv < 0.049f || pv > 4.001f) { valid = 0; break; }
                        loaded_P[j] = gov_clampf(pv, 0.15f, 4.0f);
                    }
                }
            } else if (nr == sizeof(gov_cache_blob_v1_t)) {
                gov_cache_blob_v1_t blob1;
                memcpy(&blob1, raw, sizeof blob1);
                if (blob1.magic == NX_GOV_CACHE_MAGIC &&
                    blob1.version == NX_GOV_CACHE_VERSION_V1 &&
                    blob1.pkg_hash32 == req->pkg_hash32 &&
                    (req->pkg_hash32 != 0u || blob1.reserved == NX_GOV_CACHE_NORM_EPOCH) &&
                    blob1.title_id == req->title_id &&
                    blob1.crc32 == gov_crc32(&blob1, offsetof(gov_cache_blob_v1_t, crc32))) {
                    valid = 1;
                    for (int i = 0; i < NX_GOV_ACTIONS && valid; i++) {
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float v = blob1.W[i][j];
                            if (!isfinite(v) || fabsf(v) > 0.3501f) { valid = 0; break; }
                            loaded_W[i][j] = gov_clampf(v, -0.35f, 0.35f);
                        }
                    }
                    for (int j = 0; j < NX_GOV_PHI_DIM; j++) loaded_P[j] = 1.0f;
                }
            }

            if (valid) {
                float norm = gov_w_norm(loaded_W);
                if (norm > 0.45f) {
                    float scale = 0.45f / norm;
                    for (int i = 0; i < NX_GOV_ACTIONS; i++)
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++)
                            loaded_W[i][j] *= scale;
                }
                for (int b = 1; b < 4; b++) {
                    gov_project_ctx_ball(loaded_W, loaded_W_ctx[b], 0.45f);
                }
                gov_lock();
                if (g_gov.title_id == req->title_id &&
                    g_gov.title_gen == req->title_gen) {
                    if (!g_gov.w_dirty) {
                        memcpy(g_gov.W_online, loaded_W, sizeof g_gov.W_online);
                        memcpy(g_gov.W_ctx, loaded_W_ctx, sizeof g_gov.W_ctx);
                        memcpy(g_gov.P_diag, loaded_P, sizeof g_gov.P_diag);
                        g_gov.rls_init = 1u;
                        uint32_t bkt = g_gov.active_bucket;
                        float pub_norm = (bkt > 0u && bkt < 4u)
                                             ? gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[bkt])
                                             : gov_w_norm(g_gov.W_online);
                        uint32_t norm_q10 = (uint32_t)lroundf(gov_clampf(pub_norm * 1024.0f, 0.0f, 65535.0f));
                        atomic_store_explicit(&dm_gov_ctrl_line_.online_norm_q10, norm_q10, memory_order_relaxed);
                    } else if (g_gov.evals < 32u) {
                        // Early-tick async load completion: merge disk prior (0.75) with early live updates (0.25)
                        // rather than discarding the per-title disk cache on w_dirty.
                        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                g_gov.W_online[i][j] = gov_clampf(
                                    0.75f * loaded_W[i][j] + 0.25f * g_gov.W_online[i][j], -0.35f, 0.35f);
                            }
                        }
                        for (int b = 0; b < 4; b++) {
                            float live_cn = gov_w_norm(g_gov.W_ctx[b]);
                            float w_disk = (live_cn > 1e-6f) ? 0.75f : 1.0f;
                            float w_live = 1.0f - w_disk;
                            for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                                for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                    g_gov.W_ctx[b][i][j] = gov_clampf(
                                        w_disk * loaded_W_ctx[b][i][j] + w_live * g_gov.W_ctx[b][i][j], -0.35f, 0.35f);
                                }
                            }
                        }
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float pm = fminf(g_gov.P_diag[j], loaded_P[j]);
                            g_gov.P_diag[j] = gov_clampf(pm, 0.15f, 4.0f);
                        }
                        float base_n = gov_w_norm(g_gov.W_online);
                        if (base_n > 0.45f) {
                            float sc = 0.45f / base_n;
                            for (int i = 0; i < NX_GOV_ACTIONS; i++)
                                for (int j = 0; j < NX_GOV_PHI_DIM; j++)
                                    g_gov.W_online[i][j] *= sc;
                        }
                        for (int b = 1; b < 4; b++) {
                            gov_project_ctx_ball(g_gov.W_online, g_gov.W_ctx[b], 0.45f);
                        }
                        g_gov.rls_init = 1u;
                        uint32_t bkt = g_gov.active_bucket;
                        float pub_norm = (bkt > 0u && bkt < 4u)
                                             ? gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[bkt])
                                             : gov_w_norm(g_gov.W_online);
                        uint32_t norm_q10 = (uint32_t)lroundf(gov_clampf(pub_norm * 1024.0f, 0.0f, 65535.0f));
                        atomic_store_explicit(&dm_gov_ctrl_line_.online_norm_q10, norm_q10, memory_order_relaxed);
                    }
                }
                gov_unlock();
            }
        }
    }
    free(req);
}

#if defined(__APPLE__)
static const char *const k_gov_io_q_key = "nx18.bowser.cache.io";
static void gov_io_drain_noop(void *ctx) { (void)ctx; }
static dispatch_queue_t gov_io_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        q = dispatch_queue_create("nx18.bowser.cache.io", attr);
        dispatch_queue_set_specific(q, k_gov_io_q_key, (void *)k_gov_io_q_key, NULL);
    });
    return q;
}
#endif
static void gov_atexit_flush(void) {
    dm_gov_flush_cache(1);
}

static void gov_dispatch_io(gov_async_io_t *req, void (*fn)(void *)) {
    if (!req) return;
#if defined(__APPLE__)
    dispatch_async_f(gov_io_queue(), req, fn);
#else
    fn(req);
#endif
}

static void gov_async_fs_trim(void *ctx) {
    (void)ctx;
    if (dm_fs_memory_pressure) dm_fs_memory_pressure(1);
    if (dm_guest_file_trim_urgent) (void)dm_guest_file_trim_urgent(1);
    else if (dm_guest_file_trim) (void)dm_guest_file_trim();
}

// Deterministic analytical physics fallback matching HyperGovAneNet output contract [u0..u3, z0..z7].
static void gov_analytical_eval(const float ch[NX_GOV_CHANNELS],
                                const dm_gov_sample_t *s,
                                float gpu_busy,
                                float gpu_dvfs,
                                float pclk_ratio,
                                float cpu_starve,
                                float soc_watts,
                                float present_margin_ms,
                                float fps_ratio,
                                float out_y12[NX_GOV_OUT_DIM]) {
    float th_n = (float)gov_clampi((int32_t)s->thermal_level, 0, 3) / 3.0f;
    float lp_f = s->low_power ? 1.0f : 0.0f;
    float w_n = gov_clampf(soc_watts / gov_sustain_watts(s->pcores), 0.0f, 1.5f);
    float gpu_hi = gov_clampf((gpu_busy - 0.72f) / 0.35f, -0.5f, 1.5f);
    float dvfs_p = gov_clampf((gpu_dvfs - 1.15f) / 1.15f, 0.0f, 1.5f);
    float late_p = present_margin_ms < 1.0f ? gov_clampf((1.0f - present_margin_ms) / 4.0f, 0.0f, 1.5f) : 0.0f;
    float head_p = present_margin_ms > 2.0f ? gov_clampf((present_margin_ms - 2.0f) / 6.0f, 0.0f, 1.0f) : 0.0f;
    float fps_drop = gov_clampf(1.0f - fps_ratio, 0.0f, 1.0f);
    float mem_p = ch[11];

    // u[0]: DRS target delta (negative sheds GPU load, positive raises target when cool/headroom).
    float u0 = 0.45f * head_p * (1.0f - th_n) * (1.0f - lp_f)
             - 0.75f * (gpu_hi > 0.0f ? gpu_hi : 0.0f)
             - 0.65f * dvfs_p
             - 0.65f * late_p
             - 0.60f * th_n
             - 0.75f * lp_f
             - 0.45f * fps_drop;

    // u[1]: RT budget delta (negative on demotions/thermal/P-core droop, mild boost on RT overrun while cool).
    float rt_need = (s->rt_over_delta > 0u || s->wg_late_pm > 100u) ? 0.55f : 0.0f;
    float u1 = rt_need * (1.0f - th_n) * (pclk_ratio >= 0.82f ? 1.0f : 0.0f)
             - (s->acq_dem_delta > 0u ? 0.90f : 0.0f)
             - 0.60f * th_n
             - 0.65f * lp_f
             - gov_clampf((0.80f - pclk_ratio) * 2.5f, 0.0f, 1.0f)
             - 0.35f * cpu_starve;

    // u[2]: Spin/poll diet intensity (-1 = full spin/poll, +1 = aggressive 0-spin diet).
    float u2 = -0.65f
             + 1.25f * th_n
             + 1.40f * lp_f
             + 0.75f * w_n
             + 0.55f * cpu_starve
             + 0.40f * dvfs_p
             + (s->acq_dem_delta > 0u ? 0.50f : 0.0f);

    // u[3]: ANE offload / rail pressure (> 0.25 steers unset passes to ANE).
    float u3 = -0.25f
             + 0.80f * (gpu_hi > 0.0f ? gpu_hi : 0.0f)
             + 0.65f * th_n
             + 0.55f * lp_f
             + 0.45f * w_n
             + 0.35f * late_p
             + 0.25f * (s->fg_120_active ? 1.0f : 0.0f)
             - 0.20f * ch[13];

    // 8 compact latent state features z[0..7] in [-1, +1] matching HyperGovAneNet [z0..z7, u0..u3].
    out_y12[0]  = gov_clampf(th_n * 1.4f + 0.6f * fmaxf(0.0f, w_n - 0.5f) - 0.5f, -1.0f, 1.0f);
    out_y12[1]  = gov_clampf(gpu_busy * 1.6f + 0.4f * dvfs_p - 0.8f, -1.0f, 1.0f);
    out_y12[2]  = gov_clampf(cpu_starve * 1.5f + (s->rt_over_delta > 0u ? 0.5f : 0.0f) + (1.0f - pclk_ratio) - 0.5f, -1.0f, 1.0f);
    out_y12[3]  = gov_clampf(mem_p * 2.0f + (ch[12] - 0.5f) - 0.5f, -1.0f, 1.0f);
    out_y12[4]  = gov_clampf((s->fg_120_active ? 0.5f : -0.5f) + 0.5f * late_p - 0.3f * head_p, -1.0f, 1.0f);
    out_y12[5]  = gov_clampf(head_p * (1.0f - th_n) * (1.0f - lp_f) * 2.0f - 0.5f, -1.0f, 1.0f);
    out_y12[6]  = gov_clampf(ch[13] * 2.0f - 0.6f, -1.0f, 1.0f);
    out_y12[7]  = gov_clampf((s->acq_dem_delta > 0u ? 1.0f : -0.5f) + (s->wg_late_pm > 100u ? 0.5f : 0.0f), -1.0f, 1.0f);

    // 4 control prior proposals u_base[0..3] in [-1, +1] at indices [8..11].
    out_y12[8]  = gov_clampf(u0, -1.0f, 1.0f);
    out_y12[9]  = gov_clampf(u1, -1.0f, 1.0f);
    out_y12[10] = gov_clampf(u2, -1.0f, 1.0f);
    out_y12[11] = gov_clampf(u3, -1.0f, 1.0f);
}

static float gov_compute_reward(float fps_ok,
                                float fps_shortfall,
                                float acq_dem_pen,
                                float soc_watts_norm,
                                float pclk_preserved,
                                float late_margin_pen,
                                uint32_t underrun_delta,
                                uint32_t hitch_gap_100us,
                                uint32_t period_100us) {
    float reward = 0.5f * fps_ok
                 - 2.5f * fps_shortfall
                 - 3.0f * acq_dem_pen
                 - 0.6f * soc_watts_norm
                 + 0.4f * pclk_preserved
                 - 0.8f * late_margin_pen;
    if (underrun_delta > 0u) {
        reward -= 2.0f * (float)underrun_delta;
    }
    if (hitch_gap_100us > 0u && period_100us > 0u) {
        float ratio = (float)hitch_gap_100us / (float)period_100us;
        if (ratio > 1.35f) {
            reward -= 0.35f * fminf(2.0f, ratio - 1.35f);
        }
    }
    return reward;
}

void dm_gov_reset_state(void) {
    gov_lock();
    uint32_t next_gen = g_gov.title_gen + 1u;
    memset(g_gov.hist, 0, sizeof g_gov.hist);
    memset(g_gov.hist_slow, 0, sizeof g_gov.hist_slow);
    memset(g_gov.slow_ema, 0, sizeof g_gov.slow_ema);
    g_gov.hist_head = 0u;
    g_gov.slow_head = 0u;
    g_gov.slow_subtick = 0u;
    g_gov.hist_primed = 0u;
    g_gov.prev_footprint_mb = 0u;
    g_gov.prev_audio_underruns = 0u;
    g_gov.audio_relief_ticks = 0u;
    g_gov.cold_ticks = 0u;
    g_gov.drs_up_cool_ticks = 0u;
    g_gov.in_cold_sleep = 0u;
    g_gov.last_ane_seq = 0u;
    memset(g_gov.W_online, 0, sizeof g_gov.W_online);
    gov_reset_pdiag();
    memset(g_gov.elig_z, 0, sizeof g_gov.elig_z);
    memset(g_gov.elig_du, 0, sizeof g_gov.elig_du);
    memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
    g_gov.elig_pos = 0u;
    g_gov.reward_ema = 0.0f;
    g_gov.reward_ema_init = 0u;
    g_gov.online_pause_ticks = 0u;
    g_gov.title_id = 0u;
    g_gov.title_gen = next_gen;
    g_gov.w_dirty = 0u;
    g_gov.ticks_since_save = 0u;
    g_gov.drs_delta_pm = 0;
    g_gov.rt_delta_pct = 0;
    g_gov.spin_q8 = 256;
    g_gov.poll_ns = 3000;
    g_gov.rescue_ns = NX_GOV_RESCUE_NOMINAL_NS;
    g_gov.slew_init = 0;
    g_gov.last_trim_ns = 0u;
    g_gov.trim_epoch = 0u;
    g_gov.rollbacks = 0u;
    g_gov.evals = 0u;
    g_gov.cold_evals = 0u;
    g_gov.ane_evals = 0u;
    g_gov.cpu_evals = 0u;
    g_gov.trims_fired = 0u;
    g_gov.pub_seq = 0u;
    g_gov.prev_pso_compiles = 0u;
    g_gov.prev_upload_kb = 0u;
    g_gov.prev_zstd_reads = 0u;
    g_gov.prev_zstd_kb = 0u;
    g_gov.burst_hold = 0u;
    g_gov.defer_streak = 0u;
    g_gov.shield_active_prev = 0u;
    g_gov.shields_fired = 0u;
    g_gov.heartbeats = 0u;
    g_gov.prev_tick_ns = 0u;
    g_gov.last_trim_tier = 0u;
    g_gov.os_mp_hold_ticks = 0u;
    g_gov.lifecycle_paused = 0u;
    g_gov.pre_ramps = 0u;
    g_gov.pre_ramp_active_prev = 0u;
    g_gov.pre_ramp_cooldown = 0u;
    memset(g_gov.W_ctx, 0, sizeof g_gov.W_ctx);
    g_gov.active_bucket = 0u;
    g_gov.bucket_cand = 0u;
    g_gov.bucket_dwell = 0u;
    memset(g_gov.elig_bucket, 0, sizeof g_gov.elig_bucket);
    g_gov.q_excess_j = 0.0f;
    g_gov.dvfs_fast = 1.0f;
    g_gov.dvfs_slow = 1.0f;
    g_gov.pclk_fast = 1.0f;
    g_gov.pclk_slow = 1.0f;
    g_gov.ema_init = 0u;
    g_gov.precool_active = 0u;
    g_gov.precool_hi_streak = 0u;
    g_gov.precool_lo_streak = 0u;
    g_gov.pretick_ns = 0u;
    g_gov.pretick_armed = 0u;
    g_gov.focus_cooldown_ticks = 0u;
    g_gov.fps_drop_streak = 0u;
    g_gov.prev_restrictive = 0u;
    g_gov.ah_late_streak = 0u;
    g_gov.ah_clear_streak = 0u;
    g_gov.ah_step_aside_held = 0u;
    g_gov.ah_ane_miss_streak = 0u;
    memset(g_gov.prev_u, 0, sizeof g_gov.prev_u);
    memset(g_gov.prev_ch, 0, sizeof g_gov.prev_ch);
    memset(g_gov.cached_y12, 0, sizeof g_gov.cached_y12);
    g_gov.prev_u_valid = 0u;
    g_gov.prev_ch_valid = 0u;
    g_gov.cached_y12_valid = 0u;
    g_gov.cached_y12_ane = 0u;
    g_gov.steady_ticks = 0u;
    g_gov.steady_phase = 0u;
    g_gov.vrr_hi_streak = 0u;
    g_gov.vrr_lo_streak = 0u;
    g_gov.vrr_target_hz = 0u;
    g_gov.host_scale_step = 0u;
    g_gov.host_scale_down_streak = 0u;
    g_gov.host_scale_up_streak = 0u;
    g_gov.host_scale_exog_ticks = 0u;
    g_gov.last_host_scale_ns = 0u;
    g_gov.gpu_res_trims = 0u;
    g_gov.gpu_res_cooldown_ticks = 0u;
    g_gov.gpu_res_last_tier = 0u;
    g_gov.clock_kick_hold_ticks = 0u;
    memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
    memset(g_gov.pretick_ch, 0, sizeof g_gov.pretick_ch);
    g_gov.dem_holdoff_ticks = 0u;
    g_gov.vrr_exog_ticks = 0u;
    g_gov.win_log_ticks = 0u;

    atomic_store_explicit(&dm_gov_ctrl_line_.active, 0u, memory_order_release);
    atomic_store_explicit(&dm_gov_ctrl_line_.spin_q8, 256, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rescue_ns, NX_GOV_RESCUE_NOMINAL_NS, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.poll_ns, 3000, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rec_free_cap, 64, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rail_flags, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trim_tier, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trim_epoch, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cold_sleep, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_used, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rollbacks, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.evals, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.reward_q10, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.online_norm_q10, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cold_evals, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_evals, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cpu_evals, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trims_fired, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.shield_flags, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.shields_fired, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.phase, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.edr_cap_q8, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_admit_mask, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.heartbeats, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.pre_ramps, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ah_cadence, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.scene_bucket, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.gpu_res_trims, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.seq, 0u, memory_order_release);

    atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.avail_mb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.footprint_mb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fg_ane_hits, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fg_ane_misses, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fg_120_active, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.ah_ane_inflight, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.tex_ane_inflight, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.rt_overruns, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.acq_demotions, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.wg_late_pm, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.spin_waste_us, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.audio_underruns, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, 0, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.pso_compiles, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.pso_inflight, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.upload_kb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.zstd_reads, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.zstd_kb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.hitch_max_gap_100us, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.ndve_ane_inflight, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.os_mem_pressure, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.movie_active, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.os_mp_hold, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.stream_win_kb, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.topo_passes, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.topo_draws, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.topo_args_enc, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.gpu_res_packed, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.audio_rt_telem, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.present_margin_min_us, INT32_MAX, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.present_margin_gen, 0u, memory_order_relaxed);
    gov_unlock();
}

int dm_gov_linked(void) { return 1; }

void dm_gov_note_lifecycle_pause(int paused) {
    gov_lock();
    g_gov.lifecycle_paused = paused ? 1u : 0u;
    g_gov.prev_footprint_mb = 0u;
    g_gov.prev_tick_ns = 0u;
    g_gov.pretick_armed = 0u;
    g_gov.fps_drop_streak = 0u;
    g_gov.steady_ticks = 0u;
    g_gov.steady_phase = 0u;
    g_gov.prev_u_valid = 0u;
    g_gov.prev_ch_valid = 0u;
    g_gov.cached_y12_valid = 0u;
    g_gov.win_log_ticks = 0u;
    if (!paused && g_gov.focus_cooldown_ticks < 4u) {
        g_gov.focus_cooldown_ticks = 4u;
    }
    memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
    memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
    atomic_store_explicit(&dm_gov_telem_line_.hitch_max_gap_100us, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.stream_win_kb, 0u, memory_order_relaxed);
    // Clear sub-tick streaming/topology/PSO pulse bits (0x7) while preserving focus_transition bit 3.
    atomic_fetch_and_explicit(&dm_gov_telem_line_.pre_ramp_pulse, (1u << 3), memory_order_relaxed);
    gov_unlock();
    if (paused) dm_gov_flush_cache(0);
}

void dm_gov_flush_cache(int sync) {
    gov_async_io_t *save_req = NULL;
    uint32_t pkg_hash = gov_pkg_hash();

    gov_lock();
    if (!g_gov.rls_init) gov_reset_pdiag();
    if (g_gov.w_dirty && g_gov.title_id != 0u) {
        save_req = (gov_async_io_t *)calloc(1, sizeof *save_req);
        if (save_req) {
            gov_fill_save_req_locked(save_req, g_gov.title_id, pkg_hash);
            g_gov.w_dirty = 0u;
            g_gov.ticks_since_save = 0u;
        }
    }
    gov_unlock();

    if (sync) {
        // Drain any earlier async saves queued by dm_gov_flush_cache(0) before writing or exiting.
#if defined(__APPLE__)
        dispatch_queue_t q = gov_io_queue();
        if (dispatch_get_specific(k_gov_io_q_key) != k_gov_io_q_key) {
            dispatch_sync_f(q, NULL, gov_io_drain_noop);
        }
#endif
        if (save_req) gov_cache_save_worker(save_req);
    } else if (save_req) {
        gov_dispatch_io(save_req, gov_cache_save_worker);
    }
}

void dm_gov_set_title_id(uint64_t title_id) {
    gov_async_io_t *save_req = NULL;
    gov_async_io_t *load_req = NULL;
    uint32_t pkg_hash = gov_pkg_hash();

    gov_lock();
    if (title_id == g_gov.title_id) {
        gov_unlock();
        return;
    }
    if (!g_gov.rls_init) gov_reset_pdiag();
    if (g_gov.title_id != 0u && g_gov.w_dirty) {
        save_req = (gov_async_io_t *)calloc(1, sizeof *save_req);
        if (save_req) {
            gov_fill_save_req_locked(save_req, g_gov.title_id, pkg_hash);
        }
    }

    g_gov.title_id = title_id;
    g_gov.title_gen++;
    uint32_t gen = g_gov.title_gen;
    memset(g_gov.W_online, 0, sizeof g_gov.W_online);
    memset(g_gov.W_ctx, 0, sizeof g_gov.W_ctx);
    g_gov.active_bucket = 0u;
    g_gov.bucket_cand = 0u;
    g_gov.bucket_dwell = 0u;
    gov_reset_pdiag();
    memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
    memset(g_gov.elig_bucket, 0, sizeof g_gov.elig_bucket);
    memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
    g_gov.win_log_ticks = 0u;
    g_gov.w_dirty = 0u;
    g_gov.ticks_since_save = 0u;
    g_gov.online_pause_ticks = 0u;
    atomic_store_explicit(&dm_gov_ctrl_line_.online_norm_q10, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.scene_bucket, 0u, memory_order_relaxed);

    if (title_id != 0u) {
        load_req = (gov_async_io_t *)calloc(1, sizeof *load_req);
        if (load_req) {
            load_req->title_id = title_id;
            load_req->title_gen = gen;
            load_req->pkg_hash32 = pkg_hash;
        }
    }
    gov_unlock();

    if (title_id != 0u) {
        static _Atomic int atexit_once;
        if (!atomic_exchange_explicit(&atexit_once, 1, memory_order_relaxed)) {
            (void)atexit(gov_atexit_flush);
        }
    }
    if (save_req) gov_dispatch_io(save_req, gov_cache_save_worker);
    if (load_req) gov_dispatch_io(load_req, gov_cache_load_worker);
}

static inline int gov_is_voluntary_gpu_room(int32_t th,
                                            float soc_watts,
                                            float w_env,
                                            float gpu_busy,
                                            float fps,
                                            float target_fps,
                                            float present_margin_ms) {
    float room_w = 0.8182f * w_env; // 3.60 W on 4.4 W A20/A20 Pro, scaled for M-series Macs
    return (th == 0 && soc_watts > 0.0f && soc_watts < room_w &&
            gpu_busy < 0.58f &&
            (target_fps <= 1.0f || fps >= 0.96f * target_fps) &&
            present_margin_ms >= 1.5f);
}

static inline void gov_publish_ahc_safe(uint32_t ahc) {
    // Preserve concurrent memory-pressure clears of BURST_ALLOW | BURST_BOOST from other threads.
    uint32_t cur = atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed);
    for (;;) {
        uint32_t next = ahc;
        uint32_t av_now = atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
        uint32_t mp_now = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed);
        uint32_t hold_now = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
        if ((av_now > 0u && av_now < 1800u) || mp_now >= 1u || (hold_now & NX_GOV_OS_MP_HOLD_BIT) != 0u) {
            next &= ~(NX_GOV_AHC_BURST_ALLOW | NX_GOV_AHC_BURST_BOOST);
        }
        if (next == cur) break;
        if (atomic_compare_exchange_weak_explicit(&dm_gov_ctrl_line_.ah_cadence, &cur, next,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static void gov_build_channels(float ch[NX_GOV_CHANNELS],
                               const dm_gov_sample_t *s,
                               float gpu_busy, float gpu_dvfs_eff,
                               float pclk_ratio_eff,
                               float cpu_starve, float eff_watts, float w_env,
                               int32_t th, int lp, float fps_ratio,
                               float present_margin_ms, float delta_fp_mb,
                               float drs_scale,
                               uint32_t ah_ane, uint32_t ndve_ane, uint32_t tex_ane) {
    // Build 16 normalized channels matching build_hyper_gov_coreai.py training scale 1-for-1:
    // ch[0]=direct [0..1] gpu_busy; ch[2]=pclk_ratio_eff; ch[4]=0.55*eff_watts/w_env (sustain=0.55);
    // ch[13]=strictly ANE/FG120 contention; ch[15]=fg120?1.0:(lp?0.25:0.0).
    ch[0]  = gov_clampf(gpu_busy, 0.0f, 1.0f);
    ch[1]  = gov_clampf((gpu_dvfs_eff - 1.0f) / 1.5f, 0.0f, 1.0f);
    ch[2]  = gov_clampf(pclk_ratio_eff, 0.0f, 1.0f);
    ch[3]  = gov_clampf(cpu_starve, 0.0f, 1.0f);
    ch[4]  = gov_clampf(0.55f * eff_watts / w_env, 0.0f, 1.0f);
    ch[5]  = gov_clampf((float)th / 3.0f, 0.0f, 1.0f);
    ch[6]  = gov_clampf(fps_ratio / 1.2f, 0.0f, 1.0f);
    ch[7]  = gov_clampf((present_margin_ms + 4.0f) / 12.0f, 0.0f, 1.0f);
    ch[8]  = gov_clampf((float)s->rt_over_delta / 4.0f, 0.0f, 1.0f);
    ch[9]  = gov_clampf((float)s->acq_dem_delta, 0.0f, 1.0f);
    ch[10] = gov_clampf((float)s->wg_late_pm / 1000.0f, 0.0f, 1.0f);
    ch[11] = (s->avail_mb == 0u) ? 0.0f : gov_clampf((3072.0f - (float)s->avail_mb) / 2048.0f, 0.0f, 1.0f);
    ch[12] = gov_clampf(delta_fp_mb / 128.0f, -1.0f, 1.0f) * 0.5f + 0.5f;
    ch[13] = gov_clampf((s->fg_120_active ? ((float)s->fg_ane_miss_delta / 4.0f) : 0.0f) +
                        0.35f * (float)(ah_ane + ndve_ane + (tex_ane > 0u ? 1u : 0u)), 0.0f, 1.0f);
    ch[14] = gov_clampf((drs_scale - 0.5f) / 0.5f, 0.0f, 1.0f);
    ch[15] = s->fg_120_active ? 1.0f : (lp ? 0.25f : 0.0f);

    // Clamp all channels to [0.0f, 1.0f] so CoreML ANE and NEON cpu_eval_f16 receive identical inputs.
    for (int c = 0; c < NX_GOV_CHANNELS; c++) {
        ch[c] = gov_clampf(ch[c], 0.0f, 1.0f);
    }
}

void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview) {
    if (!s_preview) return;

    float gpu_busy          = gov_clampf(gov_san(s_preview->gpu_busy, 0.0f), 0.0f, 3.0f);
    float gpu_dvfs_ratio    = gov_clampf(gov_san(s_preview->gpu_dvfs_ratio, 1.0f), 0.0f, 8.0f);
    float pclk_ghz          = gov_clampf(gov_san(s_preview->pclk_ghz, 0.0f), 0.0f, 10.0f);
    float pclk_max_ghz      = gov_clampf(gov_san(s_preview->pclk_max_ghz, 0.0f), 0.0f, 10.0f);
    float cpu_starve        = gov_clampf(gov_san(s_preview->cpu_starve, 0.0f), 0.0f, 4.0f);
    float soc_watts         = gov_clampf(gov_san(s_preview->soc_watts, 0.0f), 0.0f, 60.0f);
    float fps               = gov_clampf(gov_san(s_preview->fps, 0.0f), 0.0f, 480.0f);
    float target_fps        = gov_clampf(gov_san(s_preview->target_fps, 0.0f), 0.0f, 480.0f);
    float raw_bt_pre        = gov_san(s_preview->base_target_fps, 0.0f);
    float base_target_fps   = (raw_bt_pre > 1.0f) ? gov_clampf(raw_bt_pre, 0.0f, 480.0f) : target_fps;
    float present_margin_ms = gov_clampf(gov_san(s_preview->present_margin_ms, 0.0f), -64.0f, 64.0f);
    float drs_scale_raw     = gov_san(s_preview->drs_scale, 1.0f);
    float drs_scale         = (drs_scale_raw > 0.01f) ? gov_clampf(drs_scale_raw, 0.5f, 1.0f) : 1.0f;

    int32_t th = gov_clampi((int32_t)s_preview->thermal_level, 0, 3);
    int lp = s_preview->low_power ? 1 : 0;
    float w_env_pre = gov_sustain_watts(s_preview->pcores);
    float pclk_ratio_pre = (pclk_max_ghz > 0.1f && pclk_ghz > 0.01f)
                               ? gov_clampf(pclk_ghz / pclk_max_ghz, 0.0f, 1.5f)
                               : 1.0f;

    uint16_t preview_bc1s[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    float ch[NX_GOV_CHANNELS];

    gov_lock();
    if (g_gov.lifecycle_paused || g_gov.in_cold_sleep || g_gov.pretick_armed) {
        gov_unlock();
        return;
    }

    uint32_t active_vrr_hz = g_gov.vrr_target_hz;
    float eff_target_fps = (raw_bt_pre <= 1.0f && active_vrr_hz > 0u && (float)active_vrr_hz < target_fps)
                               ? (float)active_vrr_hz
                               : target_fps;
    if (raw_bt_pre > 1.0f && base_target_fps < eff_target_fps) {
        eff_target_fps = base_target_fps;
    }
    float fps_ratio = (eff_target_fps > 0.1f) ? gov_clampf(fps / eff_target_fps, 0.0f, 2.0f) : 1.0f;
    int voluntary_gpu_room = gov_is_voluntary_gpu_room(th, soc_watts, w_env_pre, gpu_busy, fps, eff_target_fps, present_margin_ms);
    float gpu_dvfs_eff = voluntary_gpu_room ? 1.0f : gpu_dvfs_ratio;
    int voluntary_cool_pclk = (th == 0 && !g_gov.precool_active && s_preview->acq_dem_delta == 0u &&
                               fps_ratio >= 0.96f && present_margin_ms >= 0.5f &&
                               cpu_starve < 0.18f && s_preview->wg_late_pm < 80u &&
                               gpu_dvfs_eff < 1.15f);
    float pclk_ratio_eff = voluntary_cool_pclk ? 1.0f : pclk_ratio_pre;
    float eff_watts = gov_effective_watts(s_preview->pcores, soc_watts, gpu_busy, gpu_dvfs_eff);

    float dt_ticks = 1.0f;
    if (g_gov.prev_tick_ns > 0u && s_preview->now_ns > g_gov.prev_tick_ns) {
        dt_ticks = gov_clampf((float)(s_preview->now_ns - g_gov.prev_tick_ns) / 250000000.0f, 0.25f, 8.0f);
    }
    int64_t raw_fp_diff = (g_gov.prev_footprint_mb > 0u && s_preview->footprint_mb > 0u)
                              ? ((int64_t)s_preview->footprint_mb - (int64_t)g_gov.prev_footprint_mb)
                              : 0;
    float delta_fp_mb = gov_clampf((float)raw_fp_diff / dt_ticks, -32768.0f, 32768.0f);

    uint32_t cur_pso = atomic_load_explicit(&dm_gov_telem_line_.pso_compiles, memory_order_relaxed);
    uint32_t pso_delta = (cur_pso >= g_gov.prev_pso_compiles) ? (cur_pso - g_gov.prev_pso_compiles) : cur_pso;
    uint32_t ah_ane = atomic_load_explicit(&dm_gov_telem_line_.ah_ane_inflight, memory_order_relaxed);
    uint32_t ndve_ane = atomic_load_explicit(&dm_gov_telem_line_.ndve_ane_inflight, memory_order_relaxed);
    uint32_t tex_ane = atomic_load_explicit(&dm_gov_telem_line_.tex_ane_inflight, memory_order_relaxed);

    gov_build_channels(ch, s_preview, gpu_busy, gpu_dvfs_eff, pclk_ratio_eff,
                       cpu_starve, eff_watts, w_env_pre,
                       th, lp, fps_ratio, present_margin_ms, delta_fp_mb, drs_scale,
                       ah_ane, ndve_ane, tex_ane);

    // Skip pre-stage ANE submission during 1 Hz steady ANE downshift unless waking.
    uint32_t os_mp_pre = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed);
    uint32_t gpu_res_pre = dm_gov_gpu_res_permille();
    if (th == 0 && lp == 0 && os_mp_pre == 0u && g_gov.os_mp_hold_ticks == 0u && gpu_res_pre < 860u &&
        g_gov.steady_ticks >= 12u && g_gov.cached_y12_valid &&
        g_gov.steady_phase < 3u && g_gov.prev_ch_valid && pso_delta == 0u &&
        s_preview->acq_dem_delta == 0u &&
        (eff_target_fps <= 0.1f || fps >= 0.98f * eff_target_fps) &&
        (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 0x7u) == 0u &&
        atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
        float max_d = 0.0f;
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            float d = fabsf(ch[c] - g_gov.prev_ch[c]);
            if (d > max_d) max_d = d;
        }
        if (max_d <= 0.03f) {
            gov_unlock();
            return;
        }
    }

    if (!g_gov.hist_primed) {
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            uint16_t h = gov_f32_to_f16(ch[c]);
            for (int t = 0; t < NX_GOV_WINDOW; t++) {
                preview_bc1s[c * NX_GOV_WINDOW + t] = h;
            }
        }
    } else {
        int slow_advance = (g_gov.slow_subtick + 1u >= 8u);
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            float ema_next = g_gov.slow_ema[c] + 0.25f * (ch[c] - g_gov.slow_ema[c]);
            uint16_t h_slow = gov_f32_to_f16(ema_next);
            for (int t = 0; t < NX_GOV_SLOW_WIN - 1; t++) {
                uint32_t sidx = (g_gov.slow_head + (slow_advance ? 2u : 1u) + (uint32_t)t) & (NX_GOV_SLOW_WIN - 1u);
                preview_bc1s[c * NX_GOV_WINDOW + t] = g_gov.hist_slow[c][sidx];
            }
            preview_bc1s[c * NX_GOV_WINDOW + (NX_GOV_SLOW_WIN - 1)] = h_slow;
            for (int t = 0; t < NX_GOV_FAST_WIN - 1; t++) {
                uint32_t fidx = (g_gov.hist_head + 2u + (uint32_t)t) & (NX_GOV_FAST_WIN - 1u);
                preview_bc1s[c * NX_GOV_WINDOW + NX_GOV_SLOW_WIN + t] = g_gov.hist[c][fidx];
            }
            preview_bc1s[c * NX_GOV_WINDOW + (NX_GOV_WINDOW - 1)] = gov_f32_to_f16(ch[c]);
        }
    }

    memcpy(g_gov.pretick_ch, ch, sizeof g_gov.pretick_ch);
    g_gov.pretick_armed = 1u;
    g_gov.pretick_ns = s_preview->now_ns;
    gov_unlock();

    int submitted = nvn_hyper_gov_ane_submit ? nvn_hyper_gov_ane_submit(preview_bc1s) : 0;
    if (!submitted) {
        gov_lock();
        g_gov.pretick_armed = 0u;
        gov_unlock();
    }
}

void dm_gov_tick_250ms(const dm_gov_sample_t *s) {
    if (!s) return;

    // Sanitize all float telemetry inputs before any math or FP16 conversion.
    float gpu_busy          = gov_clampf(gov_san(s->gpu_busy, 0.0f), 0.0f, 3.0f);
    float gpu_dvfs_ratio    = gov_clampf(gov_san(s->gpu_dvfs_ratio, 1.0f), 0.0f, 8.0f);
    float pclk_ghz          = gov_clampf(gov_san(s->pclk_ghz, 0.0f), 0.0f, 10.0f);
    float pclk_max_ghz      = gov_clampf(gov_san(s->pclk_max_ghz, 0.0f), 0.0f, 10.0f);
    float cpu_starve        = gov_clampf(gov_san(s->cpu_starve, 0.0f), 0.0f, 4.0f);
    float soc_watts         = gov_clampf(gov_san(s->soc_watts, 0.0f), 0.0f, 60.0f);
    float fps               = gov_clampf(gov_san(s->fps, 0.0f), 0.0f, 480.0f);
    float target_fps        = gov_clampf(gov_san(s->target_fps, 0.0f), 0.0f, 480.0f);
    float raw_bt            = gov_san(s->base_target_fps, 0.0f);
    float base_target_fps   = (raw_bt > 1.0f) ? gov_clampf(raw_bt, 0.0f, 480.0f) : target_fps;
    float present_margin_ms = gov_clampf(gov_san(s->present_margin_ms, 0.0f), -64.0f, 64.0f);
    float drs_scale_raw     = gov_san(s->drs_scale, 1.0f);
    float drs_scale         = (drs_scale_raw > 0.01f) ? gov_clampf(drs_scale_raw, 0.5f, 1.0f) : 1.0f;

    int32_t th = gov_clampi((int32_t)s->thermal_level, 0, 3);
    int lp = s->low_power ? 1 : 0;
    float pclk_ratio = (!t_gov_in_heartbeat && pclk_max_ghz > 0.1f && pclk_ghz > 0.01f)
                           ? gov_clampf(pclk_ghz / pclk_max_ghz, 0.0f, 1.5f)
                           : 1.0f;
    float w_env = gov_sustain_watts(s->pcores);

    uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    float ch[NX_GOV_CHANNELS];
    gov_async_io_t *save_req = NULL;
    uint32_t fire_trim_tier = 0u;
    uint32_t fire_gpu_trim_tier = 0u;
    uint32_t pkg_hash = gov_pkg_hash();
    char win_trace_line[1536];
    win_trace_line[0] = '\0';

    gov_lock();
    if (g_gov.lifecycle_paused) {
        gov_unlock();
        return;
    }

    uint32_t active_vrr_hz = g_gov.vrr_target_hz;
    float eff_target_fps = (raw_bt <= 1.0f && active_vrr_hz > 0u && (float)active_vrr_hz < target_fps)
                               ? (float)active_vrr_hz
                               : target_fps;
    if (raw_bt > 1.0f && base_target_fps < eff_target_fps) {
        eff_target_fps = base_target_fps;
    }
    float fps_ratio  = (eff_target_fps > 0.1f) ? gov_clampf(fps / eff_target_fps, 0.0f, 2.0f) : 1.0f;
    int voluntary_gpu_room = gov_is_voluntary_gpu_room(th, soc_watts, w_env, gpu_busy, fps, eff_target_fps, present_margin_ms);
    float gpu_dvfs_eff = voluntary_gpu_room ? 1.0f : gpu_dvfs_ratio;
    int voluntary_cool_pclk = (th == 0 && !g_gov.precool_active && s->acq_dem_delta == 0u &&
                               fps_ratio >= 0.96f && present_margin_ms >= 0.5f &&
                               cpu_starve < 0.18f && s->wg_late_pm < 80u &&
                               gpu_dvfs_eff < 1.15f);
    float pclk_ratio_eff = voluntary_cool_pclk ? 1.0f : pclk_ratio;
    float eff_watts = gov_effective_watts(s->pcores, soc_watts, gpu_busy, gpu_dvfs_eff);

    if (!g_gov.rls_init) gov_reset_pdiag();
    g_gov.evals++;
    if (s->acq_dem_delta > 0u) {
        g_gov.dem_holdoff_ticks = 120u; // 30 s post-demotion recovery window for sub-tick burst_allow
    } else if (g_gov.dem_holdoff_ticks > 0u) {
        g_gov.dem_holdoff_ticks--;
    }
    uint64_t now_eff = (s->now_ns > 0u) ? s->now_ns : ((uint64_t)g_gov.evals * UINT64_C(250000000));

    uint32_t cur_au = atomic_load_explicit(&dm_gov_telem_line_.audio_underruns, memory_order_relaxed);
    uint32_t underrun_delta = (cur_au >= g_gov.prev_audio_underruns) ? (cur_au - g_gov.prev_audio_underruns) : cur_au;
    g_gov.prev_audio_underruns = cur_au;

    // Normalize footprint slope and streaming rate deltas by actual elapsed tick interval (250 ms = 1.0 tick).
    uint64_t dt_ns = 0u;
    float dt_ticks = 1.0f;
    if (g_gov.prev_tick_ns > 0u && s->now_ns > g_gov.prev_tick_ns) {
        dt_ns = s->now_ns - g_gov.prev_tick_ns;
        dt_ticks = gov_clampf((float)(s->now_ns - g_gov.prev_tick_ns) / 250000000.0f, 0.25f, 8.0f);
    }
    if (s->now_ns > 0u) g_gov.prev_tick_ns = s->now_ns;

    int64_t raw_fp_diff = (g_gov.prev_footprint_mb > 0u && s->footprint_mb > 0u)
                              ? ((int64_t)s->footprint_mb - (int64_t)g_gov.prev_footprint_mb)
                              : 0;
    float delta_fp_mb = gov_clampf((float)raw_fp_diff / dt_ticks, -32768.0f, 32768.0f);
    int32_t fp_slope_mb = (int32_t)lroundf(delta_fp_mb);
    if (s->footprint_mb > 0u) g_gov.prev_footprint_mb = s->footprint_mb;
    atomic_store_explicit(&dm_gov_telem_line_.fp_slope_mb, fp_slope_mb, memory_order_relaxed);
    if (s->avail_mb > 0u) {
        atomic_store_explicit(&dm_gov_telem_line_.avail_mb, s->avail_mb, memory_order_relaxed);
    }
    if (s->footprint_mb > 0u) {
        atomic_store_explicit(&dm_gov_telem_line_.footprint_mb, s->footprint_mb, memory_order_relaxed);
    }

    // Wave 56 Traversal / Compile-Storm Hitch Shield telemetry deltas.
    uint32_t cur_pso = atomic_load_explicit(&dm_gov_telem_line_.pso_compiles, memory_order_relaxed);
    uint32_t pso_delta = (cur_pso >= g_gov.prev_pso_compiles) ? (cur_pso - g_gov.prev_pso_compiles) : cur_pso;
    g_gov.prev_pso_compiles = cur_pso;
    uint32_t pso_inflight = atomic_load_explicit(&dm_gov_telem_line_.pso_inflight, memory_order_relaxed);

    uint32_t cur_up_kb = atomic_load_explicit(&dm_gov_telem_line_.upload_kb, memory_order_relaxed);
    uint32_t upload_kb_delta = (cur_up_kb >= g_gov.prev_upload_kb) ? (cur_up_kb - g_gov.prev_upload_kb) : cur_up_kb;
    g_gov.prev_upload_kb = cur_up_kb;

    uint32_t cur_zr = atomic_load_explicit(&dm_gov_telem_line_.zstd_reads, memory_order_relaxed);
    uint32_t zstd_reads_delta = (cur_zr >= g_gov.prev_zstd_reads) ? (cur_zr - g_gov.prev_zstd_reads) : cur_zr;
    (void)zstd_reads_delta;
    g_gov.prev_zstd_reads = cur_zr;

    uint32_t cur_zkb = atomic_load_explicit(&dm_gov_telem_line_.zstd_kb, memory_order_relaxed);
    uint32_t zstd_kb_delta = (cur_zkb >= g_gov.prev_zstd_kb) ? (cur_zkb - g_gov.prev_zstd_kb) : cur_zkb;
    g_gov.prev_zstd_kb = cur_zkb;

    uint32_t stream_win_kb = atomic_exchange_explicit(&dm_gov_telem_line_.stream_win_kb, 0u, memory_order_relaxed);
    uint32_t pre_ramp_raw  = atomic_exchange_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 0u, memory_order_relaxed);
    uint32_t pre_ramp_bits = pre_ramp_raw & 0x7u;
    if ((pre_ramp_raw & (1u << 3)) != 0u) {
        g_gov.focus_cooldown_ticks = 4u;
    }
    uint32_t topo_passes   = atomic_load_explicit(&dm_gov_telem_line_.topo_passes, memory_order_relaxed);
    uint32_t topo_draws    = atomic_load_explicit(&dm_gov_telem_line_.topo_draws, memory_order_relaxed);
    uint32_t topo_args_enc = atomic_load_explicit(&dm_gov_telem_line_.topo_args_enc, memory_order_relaxed);

    int norm_rate = (dt_ticks > 1.5f || dt_ticks < 0.85f);
    uint32_t upload_kb_rate = norm_rate ? (uint32_t)lroundf(gov_clampf((float)upload_kb_delta / dt_ticks, 0.0f, 4000000000.0f)) : upload_kb_delta;
    uint32_t zstd_kb_rate   = norm_rate ? (uint32_t)lroundf(gov_clampf((float)zstd_kb_delta / dt_ticks, 0.0f, 4000000000.0f)) : zstd_kb_delta;
    uint32_t stream_kb_rate = norm_rate ? (uint32_t)lroundf(gov_clampf((float)stream_win_kb / dt_ticks, 0.0f, 4000000000.0f)) : stream_win_kb;

    uint32_t hitch_gap_100us = atomic_exchange_explicit(&dm_gov_telem_line_.hitch_max_gap_100us, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 0u, memory_order_relaxed);

    uint32_t spin_waste_us = atomic_exchange_explicit(&dm_gov_telem_line_.spin_waste_us, 0u, memory_order_relaxed);
    uint32_t ah_ane = atomic_load_explicit(&dm_gov_telem_line_.ah_ane_inflight, memory_order_relaxed);
    uint32_t ndve_ane = atomic_load_explicit(&dm_gov_telem_line_.ndve_ane_inflight, memory_order_relaxed);
    uint32_t tex_ane = atomic_load_explicit(&dm_gov_telem_line_.tex_ane_inflight, memory_order_relaxed);
    uint32_t os_mp = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed);
    uint32_t movie_on = atomic_load_explicit(&dm_gov_telem_line_.movie_active, memory_order_relaxed);
    uint32_t gpu_res_pm = dm_gov_gpu_res_permille();
    uint8_t audio_rt_load = dm_gov_audio_rt_load_q8();
    int host_scale_elig = dm_gov_host_scale_eligible();
    if (dm_gov_take_host_scale_transition()) {
        g_gov.host_scale_exog_ticks = 2u;
    }
    if (dm_gov_take_clock_kick()) {
        g_gov.clock_kick_hold_ticks = 32u;   // 8 s hold after GPU clock kick
    } else if (g_gov.clock_kick_hold_ticks > 0u) {
        g_gov.clock_kick_hold_ticks--;
    }

    // Sticky OS memory pressure hold (5 s = 20 ticks; cleared early on DISPATCH_MEMORYPRESSURE_NORMAL).
    // Bit 0 only; bits 8..26 carry lock-free audio RT telemetry.
    if (os_mp >= 1u) {
        g_gov.os_mp_hold_ticks = 20u;
        atomic_fetch_or_explicit(&dm_gov_telem_line_.os_mp_hold, NX_GOV_OS_MP_HOLD_BIT, memory_order_relaxed);
    } else if ((atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) & NX_GOV_OS_MP_HOLD_BIT) == 0u) {
        g_gov.os_mp_hold_ticks = 0u;
    } else if (g_gov.os_mp_hold_ticks > 0u) {
        g_gov.os_mp_hold_ticks--;
        if (g_gov.os_mp_hold_ticks == 0u) {
            atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold, ~NX_GOV_OS_MP_HOLD_BIT, memory_order_relaxed);
        }
    } else {
        atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold, ~NX_GOV_OS_MP_HOLD_BIT, memory_order_relaxed);
    }
    int os_mp_eff = (os_mp >= 1u) || (g_gov.os_mp_hold_ticks > 0u);

    uint32_t period_100us = (eff_target_fps > 1.0f) ? (uint32_t)(10000.0f / eff_target_fps) : 167u;

    // Hard Safety Supremacy Gate for Traversal / Compile-Storm Hitch Shield + Predictive Pre-Ramp (Wave 59).
    int shield_safe = (th < 2) &&
                      (lp == 0) &&
                      !(s->avail_mb > 0u && s->avail_mb < 1800u) &&
                      (fp_slope_mb < 64) &&
                      (s->acq_dem_delta == 0u) &&
                      (!os_mp_eff);
    int compile_storm = (pso_delta >= 2u) || (pso_inflight > 0u);
    int pre_ramp_trig = shield_safe &&
                        (((pre_ramp_bits & 2u) != 0u && dt_ticks <= 1.5f) ||
                         stream_kb_rate >= 2048u);
    int burst_trigger = compile_storm ||
                        pre_ramp_trig ||
                        (upload_kb_rate >= 8192u) ||
                        (zstd_kb_rate >= 2048u) ||
                        (period_100us > 0u && hitch_gap_100us >= (uint32_t)(1.35f * (float)period_100us));

    uint32_t shield_flags = 0u;
    if (!shield_safe) {
        g_gov.burst_hold = 0u;
        g_gov.defer_streak = 0u;
        g_gov.shield_active_prev = 0u;
        g_gov.pre_ramp_active_prev = 0u;
        if (g_gov.pre_ramp_cooldown > 0u) g_gov.pre_ramp_cooldown--;
    } else {
        if (burst_trigger) {
            g_gov.burst_hold = 2u;
        } else if (g_gov.burst_hold > 0u) {
            g_gov.burst_hold--;
        }
        if (g_gov.burst_hold > 0u) {
            if (!g_gov.shield_active_prev) {
                g_gov.shields_fired++;
                g_gov.shield_active_prev = 1u;
            }
            shield_flags |= NX_GOV_SHIELD_BURST_BOOST;
            if (compile_storm) shield_flags |= NX_GOV_SHIELD_COMPILE_STORM;
            if (g_gov.defer_streak < 4u) {
                shield_flags |= NX_GOV_SHIELD_DEFER_SWEEPS;
                g_gov.defer_streak++;
            } else {
                g_gov.defer_streak = 0u;
            }
        } else {
            g_gov.shield_active_prev = 0u;
            g_gov.defer_streak = 0u;
        }
        if (pre_ramp_trig) {
            shield_flags |= NX_GOV_SHIELD_PRE_RAMP;
            if (!g_gov.pre_ramp_active_prev) {
                g_gov.pre_ramps++;
                g_gov.pre_ramp_active_prev = 1u;
            }
            g_gov.pre_ramp_cooldown = 3u;
        } else {
            g_gov.pre_ramp_active_prev = 0u;
            if (g_gov.pre_ramp_cooldown > 0u) g_gov.pre_ramp_cooldown--;
        }
    }
    if (gpu_res_pm >= 860u) {
        shield_flags &= ~NX_GOV_SHIELD_DEFER_SWEEPS;
        g_gov.defer_streak = 0u;
    }
    atomic_store_explicit(&dm_gov_telem_line_.pre_ramp_inhibit,
                          (!shield_safe || g_gov.pre_ramp_cooldown > 0u) ? 1u : 0u,
                          memory_order_relaxed);

    gov_build_channels(ch, s, gpu_busy, gpu_dvfs_eff, pclk_ratio_eff,
                       cpu_starve, eff_watts, w_env,
                       th, lp, fps_ratio, present_margin_ms, delta_fp_mb, drs_scale,
                       ah_ane, ndve_ane, tex_ane);

    // Update dual-horizon BC1S FP16 sliding history rings:
    // [0..15] slow 2.0 s EMA ring (32 s soak horizon) | [16..31] fast 250 ms ring (4 s live window).
    if (!g_gov.hist_primed) {
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            uint16_t h = gov_f32_to_f16(ch[c]);
            g_gov.slow_ema[c] = ch[c];
            for (int t = 0; t < NX_GOV_FAST_WIN; t++) g_gov.hist[c][t] = h;
            for (int t = 0; t < NX_GOV_SLOW_WIN; t++) g_gov.hist_slow[c][t] = h;
        }
        g_gov.hist_head = NX_GOV_FAST_WIN - 1u;
        g_gov.slow_head = NX_GOV_SLOW_WIN - 1u;
        g_gov.slow_subtick = 0u;
        g_gov.hist_primed = 1u;
    } else {
        g_gov.hist_head = (g_gov.hist_head + 1u) & (NX_GOV_FAST_WIN - 1u);
        g_gov.slow_subtick++;
        if (g_gov.slow_subtick >= 8u) {
            g_gov.slow_subtick = 0u;
            g_gov.slow_head = (g_gov.slow_head + 1u) & (NX_GOV_SLOW_WIN - 1u);
        }
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            g_gov.hist[c][g_gov.hist_head] = gov_f32_to_f16(ch[c]);
            g_gov.slow_ema[c] += 0.25f * (ch[c] - g_gov.slow_ema[c]);
            g_gov.hist_slow[c][g_gov.slow_head] = gov_f32_to_f16(g_gov.slow_ema[c]);
        }
    }

    int pretick_was_armed = (int)g_gov.pretick_armed;
    int pretick_ok = (pretick_was_armed && s->now_ns >= g_gov.pretick_ns &&
                      (s->now_ns - g_gov.pretick_ns) <= UINT64_C(90000000));
    if (pretick_ok) {
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            float tol = (c == 8 || c == 9) ? 0.26f : 0.08f;
            if (fabsf(ch[c] - g_gov.pretick_ch[c]) > tol) {
                pretick_ok = 0;
                break;
            }
        }
    }
    g_gov.pretick_armed = 0u;

    // Zero-Hz Cold-Bypass State Machine (blocked while Hitch Shield burst_hold, OS memory pressure, FMV, high footprint, active precooling, excess watts, GPU clock droop, or active loading).
    int is_cold = (th == 0) &&
                  (lp == 0) &&
                  (!os_mp_eff) &&
                  (!g_gov.precool_active) &&
                  (movie_on == 0u) &&
                  (s->footprint_mb < 4500u) &&
                  (gpu_res_pm < 860u) &&
                  (!t_gov_in_heartbeat || ((s->avail_mb == 0u || s->avail_mb >= 2450u) &&
                                           zstd_kb_delta == 0u && pso_delta == 0u && upload_kb_delta == 0u)) &&
                  (gpu_busy < 0.55f) &&
                  (gpu_dvfs_eff < 1.35f) &&
                  (eff_watts <= 0.01f || eff_watts <= gov_sustain_watts(s->pcores)) &&
                  (pclk_max_ghz <= 0.1f || pclk_ghz >= 0.88f * pclk_max_ghz) &&
                  (eff_target_fps <= 0.1f || fps >= 0.995f * eff_target_fps) &&
                  (g_gov.host_scale_step == 0u) &&
                  (s->avail_mb == 0u || s->avail_mb > 2560u) &&
                  (s->acq_dem_delta == 0u) &&
                  (s->rt_over_delta == 0u) &&
                  (underrun_delta == 0u) &&
                  (pre_ramp_bits == 0u) &&
                  (g_gov.burst_hold == 0u) &&
                  (present_margin_ms >= 3.0f);

    if (is_cold) {
        if (g_gov.cold_ticks < 10000u) g_gov.cold_ticks++;
        if (g_gov.cold_ticks >= NX_GOV_COLD_TICKS_REQ) {
            g_gov.in_cold_sleep = 1u;
            g_gov.cold_evals++;
            g_gov.pub_seq++;
            g_gov.q_excess_j *= expf(-(dt_ticks * 0.25f) / 20.0f);
            g_gov.precool_active = 0u;
            g_gov.precool_hi_streak = 0u;
            g_gov.precool_lo_streak = 0u;
            g_gov.prev_restrictive = 0u;
            g_gov.fps_drop_streak = 0u;
            g_gov.ah_late_streak = 0u;
            g_gov.ah_clear_streak = 0u;
            g_gov.ah_step_aside_held = 0u;
            g_gov.ah_ane_miss_streak = 0u;
            g_gov.steady_ticks = 0u;
            g_gov.steady_phase = 0u;
            g_gov.prev_u_valid = 0u;
            g_gov.prev_ch_valid = 0u;
            g_gov.cached_y12_valid = 0u;
            g_gov.vrr_hi_streak = 0u;
            g_gov.vrr_lo_streak = 0u;
            g_gov.vrr_target_hz = 0u;
            g_gov.vrr_exog_ticks = 0u;
            g_gov.win_log_ticks = 0u;
            memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
            memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
            if (g_gov.focus_cooldown_ticks > 0u) g_gov.focus_cooldown_ticks--;
            if (g_gov.w_dirty && g_gov.title_id != 0u) {
                save_req = (gov_async_io_t *)calloc(1, sizeof *save_req);
                if (save_req) {
                    gov_fill_save_req_locked(save_req, g_gov.title_id, pkg_hash);
                    g_gov.w_dirty = 0u;
                    g_gov.ticks_since_save = 0u;
                }
            }
            atomic_store_explicit(&dm_gov_ctrl_line_.cold_sleep, 1u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.ane_used, 0u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.rail_flags, 0u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.shield_flags, 0u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.shields_fired, g_gov.shields_fired, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.trim_tier, 0u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.evals, g_gov.evals, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.cold_evals, g_gov.cold_evals, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_COLD_UI, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.edr_cap_q8, 0u, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.heartbeats, g_gov.heartbeats, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.pre_ramps, g_gov.pre_ramps, memory_order_relaxed);
            {
                uint32_t av_mb = atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
                int32_t fp_slp = atomic_load_explicit(&dm_gov_telem_line_.fp_slope_mb, memory_order_relaxed);
                uint32_t os_mp_t = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed);
                uint32_t os_mph_t = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
                uint32_t pulse_t = atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed);
                uint32_t pre_ramp_t = atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 0x7u;
                int burst_allow = (g_gov.dem_holdoff_ticks == 0u) && (av_mb == 0u || av_mb >= 1800u) && (fp_slp < 64) &&
                                  (os_mp_t == 0u) && ((os_mph_t & NX_GOV_OS_MP_HOLD_BIT) == 0u);
                int burst_on = burst_allow && (pulse_t != 0u || pre_ramp_t != 0u);
                uint32_t cold_ahc = 4u | (burst_allow ? NX_GOV_AHC_BURST_ALLOW : 0u) |
                                    (burst_on ? NX_GOV_AHC_BURST_BOOST : 0u);
                gov_publish_ahc_safe(cold_ahc);
            }
            atomic_store_explicit(&dm_gov_ctrl_line_.scene_bucket, 0u, memory_order_relaxed);
            if (g_gov.gpu_res_cooldown_ticks > 0u) {
                g_gov.gpu_res_cooldown_ticks--;
                if (g_gov.gpu_res_cooldown_ticks == 0u) g_gov.gpu_res_last_tier = 0u;
            }
            atomic_store_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, 0, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.gpu_res_trims, g_gov.gpu_res_trims, memory_order_relaxed);
            atomic_store_explicit(&dm_gov_ctrl_line_.active, 0u, memory_order_release);
            atomic_store_explicit(&dm_gov_ctrl_line_.seq, g_gov.pub_seq, memory_order_release);
            gov_unlock();
            if (save_req) gov_dispatch_io(save_req, gov_cache_save_worker);
            return;
        }
    } else {
        g_gov.cold_ticks = 0u;
        if (g_gov.in_cold_sleep) {
            g_gov.in_cold_sleep = 0u;
            g_gov.slew_init = 0;
            g_gov.drs_up_cool_ticks = 0u;
        }
    }

    // 1 Hz Steady ANE Downshift check: after >= 12 consecutive calm ticks with |du| < 0.02,
    // reuse cached y12 on 3 of 4 ticks, waking to 4 Hz immediately on pulse, thermal rise, or input delta > 0.03.
    float max_ch_delta = 0.0f;
    if (g_gov.prev_ch_valid) {
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            float d = fabsf(ch[c] - g_gov.prev_ch[c]);
            if (d > max_ch_delta) max_ch_delta = d;
        }
    }
    int steady_env_ok = (th == 0) && (lp == 0) && (!os_mp_eff) && (gpu_res_pm < 860u) && (!t_gov_in_heartbeat) &&
                        (shield_flags == 0u) && (pre_ramp_bits == 0u) &&
                        (pso_delta == 0u) && (s->acq_dem_delta == 0u) && (underrun_delta == 0u) &&
                        (eff_target_fps <= 0.1f || fps >= 0.98f * eff_target_fps) &&
                        (!g_gov.prev_ch_valid || max_ch_delta <= 0.03f);
    if (!steady_env_ok) {
        g_gov.steady_ticks = 0u;
        g_gov.steady_phase = 0u;
    }
    int use_steady_cache = 0;
    float cached_y12_local[NX_GOV_OUT_DIM];
    uint32_t cached_ane_used = 0u;
    if (steady_env_ok && g_gov.steady_ticks >= 12u && g_gov.cached_y12_valid) {
        if (g_gov.steady_phase < 3u) {
            use_steady_cache = 1;
            g_gov.steady_phase++;
            memcpy(cached_y12_local, g_gov.cached_y12, sizeof cached_y12_local);
            cached_ane_used = g_gov.cached_y12_ane;
        } else {
            g_gov.steady_phase = 0u;
        }
    }

    int need_pack_bc1s = !use_steady_cache ||
                         (!t_gov_in_heartbeat && g_gov.title_id != 0u && dm_log && (g_gov.win_log_ticks + 1u) >= 16u);
    if (need_pack_bc1s) {
        // Pack chronological dual-horizon [C=16, T=32] FP16 tensor:
        // t=0..15 slow 2.0 s EMA (oldest -32 s -> newest 0 s), t=16..31 fast 250 ms (oldest -3.75 s -> newest 0 s).
        for (int c = 0; c < NX_GOV_CHANNELS; c++) {
            for (int t = 0; t < NX_GOV_SLOW_WIN; t++) {
                uint32_t sidx = (g_gov.slow_head + 1u + (uint32_t)t) & (NX_GOV_SLOW_WIN - 1u);
                in_bc1s_f16[c * NX_GOV_WINDOW + t] = g_gov.hist_slow[c][sidx];
            }
            for (int t = 0; t < NX_GOV_FAST_WIN; t++) {
                uint32_t fidx = (g_gov.hist_head + 1u + (uint32_t)t) & (NX_GOV_FAST_WIN - 1u);
                in_bc1s_f16[c * NX_GOV_WINDOW + NX_GOV_SLOW_WIN + t] = g_gov.hist[c][fidx];
            }
        }
    }

    uint32_t last_ane_seq = g_gov.last_ane_seq;
    uint32_t last_ane_seq_orig = last_ane_seq;
    gov_unlock();

    // Async ANE inference + C FP16 mirror + deterministic analytical fallback (outside internal lock).
    float y12[NX_GOV_OUT_DIM];
    memset(y12, 0, sizeof y12);
    int got_y = 0;
    uint32_t ane_used = 0u;
    uint32_t new_ane_seq = last_ane_seq;

    if (use_steady_cache) {
        memcpy(y12, cached_y12_local, sizeof y12);
        got_y = 1;
        ane_used = cached_ane_used;
    } else if (pretick_ok) {
        // Zero-stall harvest: accept pre-staged ANE output only if already completed (0 ms render-thread wait).
        uint32_t seq_out = last_ane_seq;
        if (nvn_hyper_gov_ane_poll_nowait &&
            nvn_hyper_gov_ane_poll_nowait(y12, &seq_out) &&
            seq_out != last_ane_seq) {
            new_ane_seq = seq_out;
            got_y = 1;
            ane_used = 1u;
        }
    } else {
        // Skip redundant async ANE resubmit when a diverged pretick already warmed the real hardware rail;
        // drain any stale pretick sequence on that path. Still submit when mock tests run (is_rail_warm == 0)
        // or the rail is cold (submit itself advances latest_submit_id past any stale pretick).
        int skip_warm_resubmit = pretick_was_armed &&
                                 nvn_hyper_gov_ane_is_rail_warm &&
                                 nvn_hyper_gov_ane_is_rail_warm() != 0;
        if (skip_warm_resubmit) {
            if (nvn_hyper_gov_ane_poll_nowait) {
                float stale_y[NX_GOV_OUT_DIM];
                uint32_t stale_seq = last_ane_seq;
                if (nvn_hyper_gov_ane_poll_nowait(stale_y, &stale_seq) && stale_seq != last_ane_seq) {
                    last_ane_seq = stale_seq;
                    new_ane_seq = stale_seq;
                }
            }
        } else {
            int sub_ok = nvn_hyper_gov_ane_submit ? nvn_hyper_gov_ane_submit(in_bc1s_f16) : 0;
            if (sub_ok && nvn_hyper_gov_ane_poll_nowait) {
                uint32_t seq_out = last_ane_seq;
                if (nvn_hyper_gov_ane_poll_nowait(y12, &seq_out) && seq_out != last_ane_seq) {
                    new_ane_seq = seq_out;
                    got_y = 1;
                    ane_used = 1u;
                }
            }
        }
    }
    if (!got_y && nvn_hyper_gov_cpu_eval_f16) {
        if (nvn_hyper_gov_cpu_eval_f16(in_bc1s_f16, y12)) {
            got_y = 1;
            ane_used = 0u;
        }
    }
    if (got_y) {
        for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
            if (!isfinite(y12[i])) {
                got_y = 0;
                ane_used = 0u;
                break;
            }
        }
    }
    if (!got_y) {
        gov_analytical_eval(ch, s, gpu_busy, gpu_dvfs_eff, pclk_ratio_eff, cpu_starve,
                            eff_watts, present_margin_ms, fps_ratio, y12);
        ane_used = 0u;
    }

    float u_base[NX_GOV_ACTIONS];
    float z[NX_GOV_LATENT];
    for (int j = 0; j < NX_GOV_LATENT; j++)  z[j]      = gov_clampf(y12[j], -1.0f, 1.0f);
    for (int i = 0; i < NX_GOV_ACTIONS; i++) u_base[i] = gov_clampf(y12[NX_GOV_LATENT + i], -1.0f, 1.0f);

    gov_lock();

    if (new_ane_seq != last_ane_seq_orig) {
        g_gov.last_ane_seq = new_ane_seq;
    }
    if (ane_used) {
        g_gov.ane_evals++;
    } else {
        g_gov.cpu_evals++;
    }

    // Delayed self-supervised reward computation (mJ/shown_frame Pareto envelope, crediting 2x frames on fg_120_active).
    float fps_ok = (eff_target_fps <= 1.0f || fps >= 0.98f * eff_target_fps) ? 1.0f : 0.0f;
    float fps_shortfall = (eff_target_fps > 1.0f) ? gov_clampf(1.0f - (fps / eff_target_fps), 0.0f, 1.0f) : 0.0f;
    float acq_dem_pen = (s->acq_dem_delta > 0u) ? 1.0f : 0.0f;
    float soc_watts_norm = gov_clampf(eff_watts / w_env, 0.0f, 1.5f);
    float shown_fps = fps * (s->fg_120_active ? 2.0f : 1.0f);
    float mj_per_frame = (eff_watts > 0.01f && shown_fps > 1.0f) ? (eff_watts * 1000.0f / shown_fps) : 0.0f;
    float ref_fps = (eff_target_fps > 1.0f) ? eff_target_fps : 60.0f;
    float ref_mj = (w_env * 1000.0f) / ref_fps;
    float mj_norm = (mj_per_frame > 0.0f && ref_mj > 1.0f)
                        ? gov_clampf(mj_per_frame / ref_mj, 0.0f, 2.0f)
                        : soc_watts_norm;
    float energy_cost = (mj_per_frame > 0.0f) ? (0.35f * soc_watts_norm + 0.65f * mj_norm) : soc_watts_norm;
    float pclk_preserved = voluntary_cool_pclk
                               ? 1.0f
                               : ((pclk_max_ghz > 0.1f) ? gov_clampf(pclk_ghz / pclk_max_ghz, 0.0f, 1.0f) : 1.0f);
    float late_margin_pen = (present_margin_ms < 0.0f) ? gov_clampf(-present_margin_ms / 4.0f, 0.0f, 1.5f) : 0.0f;

    // Bowser Phase 12: distinguish exogenous silent/boot/loading audio queue underruns
    // (unrestricted governor, low audio RT load, zero RT overruns, nominal thermal)
    // from causal governor-induced underruns. Always grant 8-tick RT budget relief.
    int exog_underrun = (underrun_delta > 0u) &&
                        (g_gov.prev_restrictive == 0u) &&
                        (audio_rt_load < 140u) &&
                        (s->rt_over_delta == 0u) &&
                        (th == 0);
    int causal_underrun = (underrun_delta > 0u) && !exog_underrun;

    float reward = gov_compute_reward(fps_ok, fps_shortfall, acq_dem_pen, energy_cost,
                                      pclk_preserved, late_margin_pen,
                                      causal_underrun ? underrun_delta : 0u,
                                      hitch_gap_100us, period_100us);
    if (underrun_delta > 0u) {
        g_gov.audio_relief_ticks = NX_GOV_AUDIO_RELIEF_TICKS;
    }

    // Isolate online RLS state from synthetic 0-FPS heartbeats, pre-rendered FMV cutscenes, exogenous transitions, and exogenous underruns.
    int pcore_early_survival = (th >= 3) || (lp != 0) || (s->avail_mb > 0u && s->avail_mb < 1228u);
    int pcore_clpc_contested = (pclk_max_ghz >= 3.5f && pclk_ghz > 0.5f && pclk_ghz <= 1.65f &&
                                th < 2 && !pcore_early_survival &&
                                (cpu_starve >= 0.18f || (eff_target_fps > 1.0f && fps < 0.96f * eff_target_fps)));
    int rls_isolate = (t_gov_in_heartbeat != 0) || (movie_on != 0u);
    int base_rls_isolate = rls_isolate;
    int multi_frame_hitch = (period_100us > 0u && hitch_gap_100us >= (period_100us * 5u) / 2u);
    int exog_transition = (pso_delta > 0u) ||
                          compile_storm ||
                          (stream_kb_rate >= 2048u) ||
                          (zstd_kb_rate >= 1024u) ||
                          (dt_ns > 0u && dt_ns < UINT64_C(200000000)) ||
                          (g_gov.focus_cooldown_ticks > 0u) ||
                          (g_gov.host_scale_exog_ticks > 0u) ||
                          (g_gov.vrr_exog_ticks > 0u) ||
                          (period_100us > 0u && hitch_gap_100us >= (period_100us * 5u) / 2u && g_gov.prev_restrictive == 0u);
    int fps_shortfall_ev = (eff_target_fps >= 25.0f && fps > 1.0f && fps < 0.94f * eff_target_fps && s->acq_dem_delta == 0u);
    int fps_non_causal = exog_transition || (g_gov.prev_restrictive == 0u) || (pcore_clpc_contested && s->acq_dem_delta == 0u);
    if (exog_transition || (exog_underrun && s->acq_dem_delta == 0u) || (fps_shortfall_ev && g_gov.prev_restrictive == 0u) ||
        (pcore_clpc_contested && s->acq_dem_delta == 0u)) {
        rls_isolate = 1;
    }
    float r_adv = 0.0f;
    if (!rls_isolate) {
        if (!g_gov.reward_ema_init) {
            g_gov.reward_ema = reward;
            g_gov.reward_ema_init = 1u;
        } else {
            g_gov.reward_ema = 0.90f * g_gov.reward_ema + 0.10f * reward;
        }
        r_adv = gov_clampf(reward - g_gov.reward_ema, -2.0f, 2.0f);
    }

    // Per-Scene Topology RLS Context Bucket classification with 2-tick dwell hysteresis (Wave 59).
    uint32_t raw_bucket = 0u;
    if (topo_passes == 0u && topo_draws == 0u) {
        raw_bucket = 0u;
    } else if (topo_passes >= 28u || topo_draws >= 1200u || topo_args_enc >= 500u) {
        raw_bucket = 2u;
    } else if (gpu_busy >= 0.82f) {
        raw_bucket = 3u;
    } else if (topo_passes < 12u && topo_draws < 250u && gpu_busy < 0.45f) {
        raw_bucket = 0u;
    } else {
        raw_bucket = 1u;
    }
    uint32_t prev_bucket = g_gov.active_bucket;
    if (raw_bucket == g_gov.active_bucket) {
        g_gov.bucket_cand = raw_bucket;
        g_gov.bucket_dwell = 0u;
    } else if ((pre_ramp_bits & 2u) != 0u) {
        g_gov.active_bucket = raw_bucket;
        g_gov.bucket_cand = raw_bucket;
        g_gov.bucket_dwell = 0u;
    } else {
        if (raw_bucket == g_gov.bucket_cand) {
            g_gov.bucket_dwell++;
        } else {
            g_gov.bucket_cand = raw_bucket;
            g_gov.bucket_dwell = 1u;
        }
        if (g_gov.bucket_dwell >= 2u) {
            g_gov.active_bucket = raw_bucket;
            g_gov.bucket_dwell = 0u;
        }
    }
    uint32_t cur_bucket = g_gov.active_bucket;
    if (cur_bucket != prev_bucket && cur_bucket > 0u && cur_bucket < 4u) {
        float bn = gov_w_norm(g_gov.W_online);
        if (bn > 0.45f) {
            float sc = 0.45f / bn;
            for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                    g_gov.W_online[i][j] *= sc;
                }
            }
        }
        gov_project_ctx_ball(g_gov.W_online, g_gov.W_ctx[cur_bucket], 0.45f);
    }

    // Transition-Isolated Causal Rollback Shield for online diagonal-RLS head (shared W_online + scene context W_ctx[b]).
    float online_norm = (cur_bucket > 0u)
                            ? gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[cur_bucket])
                            : gov_w_norm(g_gov.W_online);
    float base_norm = gov_w_norm(g_gov.W_online);
    int parallel_2p_burst = (s->pcores == 2u) &&
                            (topo_draws >= 500u) &&
                            (th == 0) &&
                            (present_margin_ms >= 1.0f) &&
                            (s->acq_dem_delta == 0u);
    int rt_fps_distress = (g_gov.rt_delta_pct < 0 && eff_target_fps >= 25.0f &&
                           fps > 1.0f && fps < 0.96f * eff_target_fps);
    int rt_over_hard = (s->rt_over_delta >= 2u && (present_margin_ms < -0.5f || rt_fps_distress));
    if (pcore_clpc_contested && s->acq_dem_delta == 0u) {
        rt_over_hard = 0;
    }
    if (s->pcores == 2u && topo_draws >= 500u && s->rt_over_delta <= 1u) {
        rt_over_hard = 0;
    }
    int hard_bad_event = (s->acq_dem_delta > 0u) ||
                         causal_underrun ||
                         rt_over_hard;
    int causal_fps_drop = (!base_rls_isolate && fps_shortfall_ev && !fps_non_causal);
    if (causal_fps_drop) {
        if (g_gov.fps_drop_streak < 100u) g_gov.fps_drop_streak++;
    } else {
        g_gov.fps_drop_streak = 0u;
    }
    int rolled_back = 0;
    int hard_full_wipe = (s->acq_dem_delta > 0u || causal_underrun);
    int any_weight_nonzero = (online_norm > 0.0f || base_norm > 0.0f);
    if (!any_weight_nonzero && hard_full_wipe) {
        for (int b = 0; b < 4; b++) {
            if (gov_w_norm(g_gov.W_ctx[b]) > 0.0f) {
                any_weight_nonzero = 1;
                break;
            }
        }
    }
    // Never let streaming/PSO exog_transition mask causal XNU RT demotions or causal audio underruns.
    int rls_iso_rb_save = rls_isolate;
    if (hard_full_wipe && !base_rls_isolate) rls_isolate = 0;
    if (!rls_isolate && hard_bad_event && (hard_full_wipe || g_gov.online_pause_ticks == 0u) && (hard_full_wipe || any_weight_nonzero)) {
        if (hard_full_wipe) {
            memset(g_gov.W_online, 0, sizeof g_gov.W_online);
            memset(g_gov.W_ctx, 0, sizeof g_gov.W_ctx);
            gov_reset_pdiag();
            g_gov.online_pause_ticks = NX_GOV_ONLINE_PAUSE_TICKS;
            online_norm = 0.0f;
        } else {
            if (cur_bucket < 4u) {
                memset(g_gov.W_ctx[cur_bucket], 0, sizeof g_gov.W_ctx[cur_bucket]);
            }
            for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                    g_gov.W_online[i][j] *= 0.25f;
                    if (fabsf(g_gov.W_online[i][j]) < 1e-4f) g_gov.W_online[i][j] = 0.0f;
                }
            }
            g_gov.online_pause_ticks = 8u;
            online_norm = (cur_bucket > 0u)
                              ? gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[cur_bucket])
                              : gov_w_norm(g_gov.W_online);
            if (online_norm < 5e-4f) {
                memset(g_gov.W_online, 0, sizeof g_gov.W_online);
                online_norm = 0.0f;
            }
        }
        memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
        memset(g_gov.elig_bucket, 0, sizeof g_gov.elig_bucket);
        memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
        if (any_weight_nonzero) {
            g_gov.rollbacks++;
            g_gov.w_dirty = 1u;
        }
        g_gov.fps_drop_streak = 0u;
        rolled_back = 1;
    } else if (causal_fps_drop && g_gov.fps_drop_streak >= 2u && g_gov.online_pause_ticks == 0u && (online_norm > 0.0f || base_norm > 0.0f)) {
        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                g_gov.W_online[i][j] *= 0.5f;
                if (fabsf(g_gov.W_online[i][j]) < 1e-4f) g_gov.W_online[i][j] = 0.0f;
                if (cur_bucket > 0u && cur_bucket < 4u) {
                    g_gov.W_ctx[cur_bucket][i][j] *= 0.25f;
                    if (fabsf(g_gov.W_ctx[cur_bucket][i][j]) < 1e-4f) g_gov.W_ctx[cur_bucket][i][j] = 0.0f;
                }
            }
        }
        memset(g_gov.elig_valid, 0, sizeof g_gov.elig_valid);
        memset(g_gov.elig_bucket, 0, sizeof g_gov.elig_bucket);
        memset(g_gov.elig_ts_ns, 0, sizeof g_gov.elig_ts_ns);
        g_gov.rollbacks++;
        g_gov.online_pause_ticks = 8u;
        g_gov.fps_drop_streak = 0u;
        g_gov.w_dirty = 1u;
        online_norm = (cur_bucket > 0u)
                          ? gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[cur_bucket])
                          : gov_w_norm(g_gov.W_online);
        if (online_norm < 5e-4f) {
            memset(g_gov.W_online, 0, sizeof g_gov.W_online);
            if (cur_bucket > 0u && cur_bucket < 4u) {
                memset(g_gov.W_ctx[cur_bucket], 0, sizeof g_gov.W_ctx[cur_bucket]);
            }
            online_norm = 0.0f;
        }
        rolled_back = 1;
    }

    rls_isolate = rls_iso_rb_save;

    // Online Per-Title Diagonal-Covariance RLS Update (500 ms delayed eligibility, age-verified [300..800 ms]).
    uint32_t eslot = g_gov.elig_pos & (NX_GOV_ELIG_DEPTH - 1u);
    int rls_survival_now = (th >= 3) || (lp != 0) || (s->avail_mb > 0u && s->avail_mb < 1228u);
    if (!rls_isolate && !rolled_back) {
        uint64_t elig_age_ns = (g_gov.elig_ts_ns[eslot] > 0u && now_eff >= g_gov.elig_ts_ns[eslot])
                                   ? (now_eff - g_gov.elig_ts_ns[eslot])
                                   : 0u;
        int elig_age_ok = (elig_age_ns >= UINT64_C(300000000) && elig_age_ns <= UINT64_C(800000000));
        if (g_gov.online_pause_ticks > 0u) {
            g_gov.online_pause_ticks--;
        } else if (g_gov.elig_valid[eslot] && elig_age_ok && g_gov.elig_bucket[eslot] == cur_bucket) {
            float phi[NX_GOV_PHI_DIM];
            for (int j = 0; j < NX_GOV_LATENT; j++) phi[j] = g_gov.elig_z[eslot][j];
            phi[NX_GOV_LATENT] = 1.0f;

            // Self-supervised bounded corrective target residuals from observed 500 ms outcome (mJ/shown_frame Pareto).
            float target_du[NX_GOV_ACTIONS] = { 0.0f, 0.0f, 0.0f, 0.0f };
            if (fps_shortfall > 0.01f || late_margin_pen > 0.05f) {
                target_du[0] = -gov_clampf(0.25f * (fps_shortfall + late_margin_pen), 0.0f, 0.25f);
            } else if (mj_norm > 0.80f || soc_watts_norm > 0.65f) {
                float e_ex = fmaxf(mj_norm - 0.65f, soc_watts_norm - 0.55f);
                target_du[0] = -gov_clampf(0.15f * e_ex, 0.0f, 0.20f);
            } else if (reward > 0.20f && gpu_busy < 0.78f && mj_norm < 0.75f && th == 0 && !lp) {
                target_du[0] = gov_clampf(0.12f * reward, 0.0f, 0.20f);
            }

            int hitch_rls = (hitch_gap_100us > 0u && period_100us > 0u &&
                             (float)hitch_gap_100us > 1.35f * (float)period_100us);
            if (acq_dem_pen > 0.5f || pclk_preserved < 0.75f) {
                target_du[1] = -0.20f;
            } else if ((s->rt_over_delta > 0u || hitch_rls || audio_rt_load >= 185u) &&
                       th == 0 && !lp && pclk_preserved >= 0.82f) {
                target_du[1] = 0.14f;
            } else {
                target_du[1] = gov_clampf(0.06f * r_adv, -0.10f, 0.10f);
            }

            if (mj_norm > 0.65f || soc_watts_norm > 0.50f || th >= 1 || cpu_starve > 0.20f || lp || spin_waste_us > 15000u) {
                target_du[2] = gov_clampf(0.18f * (energy_cost + 0.35f * (float)th + 0.5f * cpu_starve) +
                                          0.25f * fminf(1.0f, (float)spin_waste_us / 40000.0f), 0.0f, 0.25f);
            } else if (fps_ok > 0.5f && mj_norm < 0.50f && soc_watts_norm < 0.45f) {
                target_du[2] = -0.08f;
            }

            if (gpu_busy > 0.72f || late_margin_pen > 0.05f || mj_norm > 0.70f || soc_watts_norm > 0.55f || th >= 1 ||
                fp_slope_mb >= 24 || os_mp >= 1u) {
                target_du[3] = gov_clampf(0.18f * (gpu_busy + late_margin_pen +
                                                   0.25f * fmaxf(0.0f, mj_norm - 0.60f) +
                                                   (os_mp >= 1u ? 0.5f : 0.0f) +
                                                   (fp_slope_mb >= 24 ? 0.35f : 0.0f)), 0.0f, 0.25f);
            } else if (s->fg_ane_miss_delta > 0u) {
                target_du[3] = -0.12f;
            }

            const float lambda = 0.995f;
            float denom = lambda;
            for (int m = 0; m < NX_GOV_PHI_DIM; m++) {
                denom += g_gov.P_diag[m] * phi[m] * phi[m];
            }
            float k_gain[NX_GOV_PHI_DIM];
            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                k_gain[j] = (g_gov.P_diag[j] * phi[j]) / denom;
            }
            // Anti-windup + undecayed rank-1 RLS: preserve learned orthogonal scene directions across calm periods,
            // prevent self-ratcheting when target_du[i] == 0, and block integration while an actuator is shield-clamped.
            float act_err[NX_GOV_ACTIONS];
            for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                float prev_du = g_gov.elig_du[eslot][i];
                float adv_term = (fabsf(target_du[i]) >= 1e-4f) ? (0.15f * r_adv * prev_du) : 0.0f;
                float err = gov_clampf(target_du[i] - prev_du + adv_term, -0.5f, 0.5f);
                int clamped_dir = 0;
                if (i == 0) {
                    clamped_dir = (err < 0.0f && g_gov.drs_delta_pm <= -130) ||
                                  (err > 0.0f && (g_gov.drs_delta_pm >= 70 || th >= 1 || g_gov.precool_active || rls_survival_now));
                } else if (i == 1) {
                    clamped_dir = (err < 0.0f && g_gov.rt_delta_pct <= -25) ||
                                  (err > 0.0f && (g_gov.rt_delta_pct >= 20 || th >= 1 || lp || rls_survival_now || s->acq_dem_delta > 0u));
                } else if (i == 2) {
                    clamped_dir = (err > 0.0f && g_gov.spin_q8 <= 0 && g_gov.poll_ns <= 0) ||
                                  (err < 0.0f && g_gov.spin_q8 >= 256 && g_gov.poll_ns >= 3000);
                } else if (i == 3) {
                    clamped_dir = g_gov.prev_u_valid &&
                                  ((err > 0.0f && g_gov.prev_u[3] >= 0.95f) ||
                                   (err < 0.0f && g_gov.prev_u[3] <= -0.95f));
                }
                act_err[i] = clamped_dir ? 0.0f : err;
            }
            int any_act_err = 0;
            for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                if (fabsf(act_err[i]) > 1e-7f) { any_act_err = 1; break; }
            }
            if (any_act_err) {
                if (cur_bucket == 0u) {
                    const float lr = 0.025f;
                    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                        if (act_err[i] == 0.0f) continue;
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float w = g_gov.W_online[i][j] + lr * act_err[i] * k_gain[j];
                            g_gov.W_online[i][j] = gov_clampf(w, -0.35f, 0.35f);
                        }
                    }
                } else {
                    const float lr_base = 0.008f;
                    const float lr_ctx  = 0.020f;
                    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                        if (act_err[i] == 0.0f) continue;
                        for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                            float wb = g_gov.W_online[i][j] + lr_base * act_err[i] * k_gain[j];
                            float wc = g_gov.W_ctx[cur_bucket][i][j] + lr_ctx * act_err[i] * k_gain[j];
                            g_gov.W_online[i][j] = gov_clampf(wb, -0.35f, 0.35f);
                            g_gov.W_ctx[cur_bucket][i][j] = gov_clampf(wc, -0.35f, 0.35f);
                        }
                    }
                }
                for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                    float p_next = (g_gov.P_diag[j] - k_gain[j] * phi[j] * g_gov.P_diag[j]) / lambda;
                    g_gov.P_diag[j] = gov_clampf(p_next, 0.15f, 4.0f);
                }
                if (cur_bucket == 0u) {
                    online_norm = gov_w_norm(g_gov.W_online);
                    if (online_norm > 0.45f) {
                        float scale = 0.45f / online_norm;
                        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                g_gov.W_online[i][j] *= scale;
                            }
                        }
                        online_norm = 0.45f;
                    }
                } else {
                    float bn = gov_w_norm(g_gov.W_online);
                    if (bn > 0.45f) {
                        float sc = 0.45f / bn;
                        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                g_gov.W_online[i][j] *= sc;
                            }
                        }
                    }
                    online_norm = gov_w_pair_norm(g_gov.W_online, g_gov.W_ctx[cur_bucket]);
                    if (online_norm > 0.45f) {
                        float scale = 0.45f / online_norm;
                        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
                            for (int j = 0; j < NX_GOV_PHI_DIM; j++) {
                                g_gov.W_online[i][j] *= scale;
                                g_gov.W_ctx[cur_bucket][i][j] *= scale;
                            }
                        }
                        online_norm = 0.45f;
                    }
                }
                g_gov.w_dirty = 1u;
            }
        }
    }

    // Evaluate bounded online residual du[0..3] for current latent z[0..7] using W_online (+ W_ctx[b] when b > 0).
    float du[NX_GOV_ACTIONS];
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        float acc = g_gov.W_online[i][NX_GOV_LATENT] +
                    (cur_bucket > 0u ? g_gov.W_ctx[cur_bucket][i][NX_GOV_LATENT] : 0.0f);
        for (int j = 0; j < NX_GOV_LATENT; j++) {
            float wij = g_gov.W_online[i][j] +
                        (cur_bucket > 0u ? g_gov.W_ctx[cur_bucket][i][j] : 0.0f);
            acc += wij * z[j];
        }
        du[i] = gov_clampf(acc, -0.25f, 0.25f);
    }

    // Record current (z, du, bucket, timestamp) into 2-tick delayed eligibility slot; invalidate & advance when isolated.
    if (!rls_isolate && !rolled_back && g_gov.online_pause_ticks == 0u) {
        memcpy(g_gov.elig_z[eslot], z, sizeof z);
        memcpy(g_gov.elig_du[eslot], du, sizeof du);
        g_gov.elig_valid[eslot] = 1u;
        g_gov.elig_bucket[eslot] = cur_bucket;
        g_gov.elig_ts_ns[eslot] = now_eff;
        g_gov.elig_pos = (g_gov.elig_pos + 1u) & (NX_GOV_ELIG_DEPTH - 1u);
    } else {
        g_gov.elig_valid[eslot] = 0u;
        g_gov.elig_ts_ns[eslot] = 0u;
        g_gov.elig_pos = (g_gov.elig_pos + 1u) & (NX_GOV_ELIG_DEPTH - 1u);
    }

    // Periodic <= once per 30 s (120 ticks) async persistence when dirty.
    g_gov.ticks_since_save++;
    if (g_gov.title_id != 0u && g_gov.w_dirty && g_gov.ticks_since_save >= NX_GOV_SAVE_INTERVAL) {
        save_req = (gov_async_io_t *)calloc(1, sizeof *save_req);
        if (save_req) {
            gov_fill_save_req_locked(save_req, g_gov.title_id, pkg_hash);
            g_gov.w_dirty = 0u;
            g_gov.ticks_since_save = 0u;
        }
    }

    // Combine base + online residual action vector u[0..3] in [-1, +1].
    float u[NX_GOV_ACTIONS];
    for (int i = 0; i < NX_GOV_ACTIONS; i++) {
        u[i] = gov_clampf(u_base[i] + du[i], -1.0f, 1.0f);
    }

    // Update 1 Hz Steady ANE Downshift tracker using |u[k] - prev_u[k]| < 0.02f.
    float max_u_delta = 0.0f;
    if (g_gov.prev_u_valid) {
        for (int i = 0; i < NX_GOV_ACTIONS; i++) {
            float d = fabsf(u[i] - g_gov.prev_u[i]);
            if (d > max_u_delta) max_u_delta = d;
        }
    }
    if (steady_env_ok && g_gov.prev_u_valid && max_u_delta < 0.02f) {
        if (g_gov.steady_ticks < 10000u) g_gov.steady_ticks++;
    } else {
        g_gov.steady_ticks = 0u;
        g_gov.steady_phase = 0u;
    }
    memcpy(g_gov.prev_u, u, sizeof g_gov.prev_u);
    g_gov.prev_u_valid = 1u;
    memcpy(g_gov.prev_ch, ch, sizeof g_gov.prev_ch);
    g_gov.prev_ch_valid = 1u;
    if (!use_steady_cache) {
        memcpy(g_gov.cached_y12, y12, sizeof g_gov.cached_y12);
        g_gov.cached_y12_valid = 1u;
        g_gov.cached_y12_ane = ane_used;
    }

    // Deterministic Safety Shield + Asymmetric Slew-Rate Clamps.
    int survival = (th >= 3) || (lp != 0) || (s->avail_mb > 0u && s->avail_mb < 1228u);
    int fmv_eco  = (movie_on != 0u) && !survival && (th < 2);

    // Leaky Excess-Watt Joule-Integral + CLPC Clock-Droop Smooth Pre-Cooling (Wave 59).
    float w_sustain = (s->pcores > 0u && s->pcores <= 2u) ? 4.4f : (w_env * 1.15f);
    float dt_s = dt_ticks * 0.25f;
    float decay = expf(-dt_s / 20.0f);
    if (eff_watts > 0.01f) {
        g_gov.q_excess_j = gov_clampf(g_gov.q_excess_j * decay + (eff_watts - w_sustain) * dt_s, 0.0f, 48.0f);
    } else {
        g_gov.q_excess_j *= decay;
    }
    float dvfs_eff = voluntary_gpu_room ? 1.0f : ((gpu_dvfs_ratio >= 0.5f) ? gpu_dvfs_ratio : 1.0f);
    if (!g_gov.ema_init) {
        g_gov.dvfs_fast = dvfs_eff;
        g_gov.dvfs_slow = dvfs_eff;
        g_gov.pclk_fast = pclk_ratio_eff;
        g_gov.pclk_slow = pclk_ratio_eff;
        g_gov.ema_init = 1u;
    } else {
        if (gpu_dvfs_ratio >= 0.5f || voluntary_gpu_room) {
            g_gov.dvfs_fast = 0.60f * g_gov.dvfs_fast + 0.40f * dvfs_eff;
            g_gov.dvfs_slow = 0.92f * g_gov.dvfs_slow + 0.08f * dvfs_eff;
        }
        if (pclk_max_ghz > 0.1f) {
            g_gov.pclk_fast = 0.60f * g_gov.pclk_fast + 0.40f * pclk_ratio_eff;
            g_gov.pclk_slow = 0.92f * g_gov.pclk_slow + 0.08f * pclk_ratio_eff;
        }
    }
    float j_term = gov_clampf((g_gov.q_excess_j - 10.0f) / 22.0f, 0.0f, 1.0f);
    float gpu_droop = voluntary_gpu_room
        ? 0.0f
        : fmaxf(0.0f, g_gov.dvfs_fast - g_gov.dvfs_slow - 0.08f);
    float d_term = (eff_watts > w_sustain || (eff_watts <= 0.01f && gpu_busy >= 0.72f))
        ? gov_clampf(2.2f * gpu_droop +
                     2.8f * fmaxf(0.0f, g_gov.pclk_slow - g_gov.pclk_fast - 0.05f), 0.0f, 1.0f)
        : 0.0f;
    float therm_pressure = gov_clampf(fmaxf(j_term, 0.75f * j_term + 0.55f * d_term), 0.0f, 1.0f);
    if (th == 0 && !survival && !t_gov_in_heartbeat && !fmv_eco) {
        if (!g_gov.precool_active) {
            if (therm_pressure >= 0.55f) {
                g_gov.precool_hi_streak++;
                if (g_gov.precool_hi_streak >= 2u) {
                    g_gov.precool_active = 1u;
                    g_gov.precool_hi_streak = 0u;
                    g_gov.precool_lo_streak = 0u;
                }
            } else {
                g_gov.precool_hi_streak = 0u;
            }
        } else {
            if (therm_pressure <= 0.25f) {
                g_gov.precool_lo_streak++;
                if (g_gov.precool_lo_streak >= 4u) {
                    g_gov.precool_active = 0u;
                    g_gov.precool_hi_streak = 0u;
                    g_gov.precool_lo_streak = 0u;
                }
            } else {
                g_gov.precool_lo_streak = 0u;
            }
        }
    } else if (th != 0 || survival) {
        g_gov.precool_active = 0u;
        g_gov.precool_hi_streak = 0u;
        g_gov.precool_lo_streak = 0u;
    }

    if (!g_gov.slew_init) {
        g_gov.drs_delta_pm = 0;
        g_gov.rt_delta_pct = 0;
        g_gov.spin_q8 = 256;
        g_gov.poll_ns = 3000;
        g_gov.rescue_ns = NX_GOV_RESCUE_NOMINAL_NS;
        g_gov.slew_init = 1;
    }

    int drs_cool_ok = (!t_gov_in_heartbeat) &&
                      (th == 0) &&
                      (lp == 0) &&
                      (!g_gov.precool_active) &&
                      (s->acq_dem_delta == 0u) &&
                      (present_margin_ms >= 1.5f) &&
                      (eff_target_fps <= 0.1f || fps >= 0.98f * eff_target_fps) &&
                      (voluntary_cool_pclk || pclk_max_ghz <= 0.1f || pclk_ghz >= 0.80f * pclk_max_ghz) &&
                      (gpu_dvfs_eff < 1.35f);
    if (!t_gov_in_heartbeat) {
        if (drs_cool_ok) {
            if (g_gov.drs_up_cool_ticks < 10000u) g_gov.drs_up_cool_ticks++;
        } else {
            g_gov.drs_up_cool_ticks = 0u;
        }
    }

    // 1. drs_delta_pm in [-130..+70]: fast step-down <= 45/tick (smooth <= 15/tick under th==0 precool); 4 cool ticks before step-up <= 20/tick.
    int32_t tgt_drs = (u[0] >= 0.0f) ? (int32_t)lroundf(u[0] * 70.0f) : (int32_t)lroundf(u[0] * 130.0f);
    tgt_drs = gov_clampi(tgt_drs, -130, 70);
    if ((shield_flags & NX_GOV_SHIELD_PRE_RAMP) != 0u && gpu_busy > 0.68f) {
        tgt_drs = gov_clampi(tgt_drs - 15, -130, 70);
    }
    int precool_drove_drs = 0;
    if (th >= 2) {
        if (tgt_drs > -60) tgt_drs = -60;
    } else if (th == 1 || gpu_dvfs_eff >= 1.5f || present_margin_ms < 0.0f) {
        if (tgt_drs > 0) tgt_drs = 0;
    } else if (g_gov.precool_active && !survival) {
        g_gov.drs_up_cool_ticks = 0u;
        int32_t precool_cap = -(int32_t)lroundf(36.0f * therm_pressure);
        if (tgt_drs > precool_cap) {
            tgt_drs = precool_cap;
            precool_drove_drs = 1;
        }
    }
    int32_t drs_out = g_gov.drs_delta_pm;
    if (survival) {
        drs_out = -130;
    } else if (tgt_drs < drs_out) {
        int32_t drop = drs_out - tgt_drs;
        int32_t max_drop = ((precool_drove_drs || g_gov.precool_active) && th == 0 && gpu_dvfs_eff < 1.5f && present_margin_ms >= 0.0f) ? 15 : 45;
        if (drop > max_drop) drop = max_drop;
        drs_out -= drop;
    } else if (tgt_drs > drs_out) {
        if (g_gov.drs_up_cool_ticks >= NX_GOV_DRS_UP_COOL_REQ) {
            int32_t rise = tgt_drs - drs_out;
            if (rise > 20) rise = 20;
            drs_out += rise;
        }
    }
    drs_out = gov_clampi(drs_out, -130, 70);
    g_gov.drs_delta_pm = drs_out;

    // 2. rt_delta_pct in [-25..+20]: instant step-down on acq_dem_delta / th>=2 / pclk_ratio<0.68.
    int32_t tgt_rt = (u[1] >= 0.0f) ? (int32_t)lroundf(u[1] * 20.0f) : (int32_t)lroundf(u[1] * 25.0f);
    tgt_rt = gov_clampi(tgt_rt, -25, 20);
    int rt_boost_ok = (th == 0) && (lp == 0) && (pclk_ratio_eff >= 0.82f) && (s->acq_dem_delta == 0u);
    int burst_boost = ((shield_flags & NX_GOV_SHIELD_BURST_BOOST) != 0u) && shield_safe;
    if (burst_boost && rt_boost_ok && tgt_rt < 15) tgt_rt = 15;
    if (audio_rt_load >= 185u && rt_boost_ok && tgt_rt < 10) tgt_rt = 10;
    if (!rt_boost_ok && tgt_rt > 0) tgt_rt = 0;
    if (fmv_eco && fps_ok > 0.5f && s->rt_over_delta == 0u && underrun_delta == 0u && audio_rt_load < 185u && tgt_rt > -12) {
        tgt_rt = -12;
    }

    int32_t rt_out = g_gov.rt_delta_pct;
    if (survival) {
        rt_out = -25;
    } else if (s->acq_dem_delta > 0u || th >= 2 || pclk_ratio_eff < 0.68f) {
        int32_t floor_rt = (th >= 2 && s->acq_dem_delta > 0u) ? -25 : -15;
        if (tgt_rt > floor_rt) tgt_rt = floor_rt;
        rt_out = (tgt_rt < rt_out) ? tgt_rt : floor_rt;
    } else if (tgt_rt < rt_out) {
        int32_t drop = rt_out - tgt_rt;
        int32_t max_drop = (g_gov.rt_delta_pct > 0 && tgt_rt >= 0) ? 5 : 10;
        if (drop > max_drop) drop = max_drop;
        rt_out -= drop;
    } else if (tgt_rt > rt_out) {
        int32_t rise = tgt_rt - rt_out;
        int32_t max_rise = ((burst_boost || audio_rt_load >= 185u) && rt_boost_ok) ? 15 : 5;
        if (rise > max_rise) rise = max_rise;
        rt_out += rise;
    }
    if (audio_rt_load >= 185u && !survival && th < 2 && s->acq_dem_delta == 0u && rt_out < 0) {
        rt_out = 0;
    }
    if (g_gov.audio_relief_ticks > 0u) {
        if (!survival && rt_out < 0) rt_out = 0;
        g_gov.audio_relief_ticks--;
    }
    if (parallel_2p_burst && !survival && !lp && rt_out < 0) {
        rt_out = 0;
    }
    rt_out = gov_clampi(rt_out, -25, 20);
    g_gov.rt_delta_pct = rt_out;

    // CLPC P-core floor spin-shedding (Wave 60 + contested CLPC clamp recovery):
    // Keep NX_GOV_AHC_PCORE_FLOOR asserted during both cool voluntary floor (fps >= 0.96*target)
    // and contested CLPC P-core clamps (pclk <= 1.65 GHz, th < 2, cpu_starve >= 0.18 or fps < 0.96*target)
    // so audren RT budget stays protected and spin waste sheds aggressively to release the clamp.
    int pcore_voluntary_floor = (pclk_max_ghz >= 3.5f && pclk_ghz > 0.5f && pclk_ghz <= 1.58f &&
                                 (eff_target_fps <= 1.0f || fps >= 0.96f * eff_target_fps) &&
                                 cpu_starve < 0.18f && shield_flags == 0u);
    int pcore_floor = pcore_voluntary_floor || pcore_clpc_contested;

    // 3. spin_q8 in [0..256]: capped <= 64 at th==1, 0 at th>=2 or low_power; FMV eco caps tgt<=48 & out<=64; P-core floor caps <=96 (<=32/64 contested).
    float t2 = gov_clampf((u[2] + 1.0f) * 0.5f, 0.0f, 1.0f);
    int32_t tgt_spin = gov_clampi((int32_t)lroundf(256.0f * (1.0f - t2)), 0, 256);
    int32_t spin_out = g_gov.spin_q8;
    if (th >= 2 || lp || survival || s->acq_dem_delta > 0u) {
        spin_out = 0;
    } else {
        int32_t spin_cap = pcore_clpc_contested ? (cpu_starve >= 0.45f ? 32 : 64) : (pcore_floor ? 96 : 256);
        int32_t max_drop = pcore_clpc_contested ? 96 : 64;
        if (th == 1 && tgt_spin > 64) tgt_spin = 64;
        if (fmv_eco && tgt_spin > 48) tgt_spin = 48;
        if (pcore_clpc_contested && tgt_spin > 32) tgt_spin = 32;
        else if (pcore_floor && tgt_spin > 96) tgt_spin = 96;
        if (tgt_spin < spin_out) {
            int32_t drop = spin_out - tgt_spin;
            if (drop > max_drop) drop = max_drop;
            spin_out -= drop;
        } else if (tgt_spin > spin_out) {
            int32_t rise = tgt_spin - spin_out;
            if (rise > 32) rise = 32;
            spin_out += rise;
        }
        if (th == 1 && spin_out > 64) spin_out = 64;
        if (fmv_eco && spin_out > 64) spin_out = 64;
        if (pcore_floor && spin_out > spin_cap) spin_out = spin_cap;
    }
    spin_out = gov_clampi(spin_out, 0, 256);
    g_gov.spin_q8 = spin_out;

    // 4. poll_ns in [0..3000]: 0 at th>=1, low_power, FMV eco, or contested CLPC floor with cpu_starve>=0.35; capped <= 400 (<=200 contested).
    int32_t poll_cap = pcore_clpc_contested ? (cpu_starve >= 0.35f ? 0 : 200) : (pcore_floor ? 400 : 3000);
    int32_t tgt_poll = gov_clampi((int32_t)lroundf(3000.0f * (1.0f - t2)), 0, 3000);
    if (pcore_clpc_contested) tgt_poll = 0;
    else if (pcore_floor && tgt_poll > 400) tgt_poll = 400;
    int32_t poll_out = g_gov.poll_ns;
    if (th >= 1 || lp || survival || s->acq_dem_delta > 0u || fmv_eco || (pcore_clpc_contested && poll_cap == 0)) {
        poll_out = 0;
    } else if (tgt_poll < poll_out) {
        int32_t drop = poll_out - tgt_poll;
        if (drop > 750) drop = 750;
        poll_out -= drop;
    } else if (tgt_poll > poll_out) {
        int32_t rise = tgt_poll - poll_out;
        if (rise > 375) rise = 375;
        poll_out += rise;
    }
    if (pcore_floor && poll_out > poll_cap) poll_out = poll_cap;
    poll_out = gov_clampi(poll_out, 0, 3000);
    g_gov.poll_ns = poll_out;

    // 5. rescue_ns in [900000..4500000]: >= 4000000 at th>=2; tightened toward 950000 only under cool RT/WG pressure.
    int32_t rescue_out = NX_GOV_RESCUE_NOMINAL_NS;
    if (survival || th >= 3) {
        rescue_out = NX_GOV_RESCUE_SURVIVAL_NS;
    } else if (th >= 2 || lp) {
        rescue_out = NX_GOV_RESCUE_HOT_NS;
    } else if (th == 1) {
        rescue_out = NX_GOV_RESCUE_NOMINAL_NS + (int32_t)lroundf(750000.0f * t2);
    } else if (s->acq_dem_delta == 0u && (s->rt_over_delta > 0u || s->wg_late_pm > 100u)) {
        rescue_out = NX_GOV_RESCUE_TIGHT_NS + (int32_t)lroundf(200000.0f * gov_clampf(0.5f - 0.5f * u[1], 0.0f, 1.0f));
    } else if (s->acq_dem_delta > 0u) {
        rescue_out = 2500000;
    } else if (burst_boost && rescue_out > 1050000) {
        rescue_out = 1050000;
    }
    rescue_out = gov_clampi(rescue_out, NX_GOV_RESCUE_MIN_NS, NX_GOV_RESCUE_SURVIVAL_NS);
    g_gov.rescue_ns = rescue_out;

    // 6. rec_free_cap: 16 when avail_mb < 1900, 32 when < 2300, footprint >= 4800, or survival, <= 24 during FMV eco, else 64.
    int32_t rec_cap = 64;
    if (s->avail_mb > 0u && s->avail_mb < 1900u) {
        rec_cap = 16;
    } else if ((s->avail_mb > 0u && s->avail_mb < 2300u) || s->footprint_mb >= 4800u || survival) {
        rec_cap = 32;
    }
    if (fmv_eco && rec_cap > 24) {
        rec_cap = 24;
    }

    // 7. rail_flags bitmask (strictly 5 bits 0x01..0x10).
    uint32_t rails = 0u;
    if (gpu_busy > 0.72f || th >= 1 || u[3] > 0.25f || g_gov.precool_active) {
        rails |= NX_GOV_RAIL_PREFER_ANE;
    }
    if (gpu_busy > 0.82f || (s->fg_120_active && present_margin_ms < 2.2f) || th >= 1) {
        rails |= NX_GOV_RAIL_SUPPRESS_GPU_ML;
    }
    uint32_t presents_est = (fps > 0.0f && dt_s > 0.0f) ? (uint32_t)lroundf(fps * dt_s) : 0u;
    int in_transition = (th <= 1 && !lp && !survival &&
                         (exog_transition || shield_flags != 0u || multi_frame_hitch || presents_est <= 2u));
    if (s->fg_ane_miss_delta >= 2u) {
        if (g_gov.ah_ane_miss_streak < 100u) g_gov.ah_ane_miss_streak++;
    } else if (s->fg_ane_miss_delta == 0u || !s->fg_120_active) {
        g_gov.ah_ane_miss_streak = 0u;
    }
    int ah_ane_contended = (s->fg_ane_miss_delta >= 4u) || (g_gov.ah_ane_miss_streak >= 2u);
    int ah_ane_ded = dm_gov_autohdr_ane_active() && !ah_ane_contended;
    int ah_hard_aside = (th >= 2) || lp || survival ||
                        (s->avail_mb > 0u && s->avail_mb < 1434u) ||
                        ah_ane_contended ||
                        (!ah_ane_ded && !in_transition && present_margin_ms <= -3.5f);
    if (ah_hard_aside) {
        g_gov.ah_step_aside_held = 1u;
        g_gov.ah_late_streak = 3u;
        g_gov.ah_clear_streak = 0u;
        rails |= NX_GOV_RAIL_AUTOHDR_STEP_ASIDE;
    } else if (ah_ane_ded) {
        // Dedicated ANE Auto-HDR runs off the GPU critical path; do not step aside on GPU present_margin_ms,
        // but honor a 4-tick (1.0 s) recovery hold before resuming from a prior step-aside to prevent flapping.
        g_gov.ah_late_streak = 0u;
        if (g_gov.ah_step_aside_held) {
            g_gov.ah_clear_streak++;
            if (g_gov.ah_clear_streak >= 4u) {
                g_gov.ah_step_aside_held = 0u;
                g_gov.ah_clear_streak = 0u;
            } else {
                rails |= NX_GOV_RAIL_AUTOHDR_STEP_ASIDE;
            }
        } else {
            g_gov.ah_clear_streak = 0u;
        }
    } else {
        float ah_soft_margin_ms = (th == 0 && !lp && !survival && gpu_busy < 0.62f && !in_transition)
                                      ? -2.5f
                                      : -1.0f;
        if (present_margin_ms < ah_soft_margin_ms) {
            g_gov.ah_clear_streak = 0u;
            if (g_gov.ah_late_streak < 100u) g_gov.ah_late_streak++;
            if (g_gov.ah_late_streak >= 3u) g_gov.ah_step_aside_held = 1u;
        } else {
            g_gov.ah_late_streak = 0u;
            if (g_gov.ah_step_aside_held) {
                g_gov.ah_clear_streak++;
                if (g_gov.ah_clear_streak >= 4u) {
                    g_gov.ah_step_aside_held = 0u;
                    g_gov.ah_clear_streak = 0u;
                }
            }
        }
        if (g_gov.ah_step_aside_held) {
            rails |= NX_GOV_RAIL_AUTOHDR_STEP_ASIDE;
        }
    }
    if (th >= 2 || (s->avail_mb > 0u && s->avail_mb < 1638u) || lp) {
        rails |= NX_GOV_RAIL_NDVE_STEP_ASIDE;
    }
    if (s->fg_ane_miss_delta > 1u || (s->avail_mb > 0u && s->avail_mb < 1843u) || th >= 2 || lp || burst_boost ||
        (shield_flags & NX_GOV_SHIELD_PRE_RAMP) != 0u || gpu_res_pm >= 860u) {
        rails |= NX_GOV_RAIL_PAUSE_TEX_ANE;
    }
    if (survival) {
        rails |= NX_GOV_RAIL_PREFER_ANE |
                 NX_GOV_RAIL_SUPPRESS_GPU_ML |
                 NX_GOV_RAIL_AUTOHDR_STEP_ASIDE |
                 NX_GOV_RAIL_NDVE_STEP_ASIDE |
                 NX_GOV_RAIL_PAUSE_TEX_ANE;
    }

    // 7b. 5-client ANE admission arbiter, synthetic EDR headroom cap, and workload phase classifier (Wave 57/58).
    uint32_t admit = NX_GOV_ANE_ADMIT_ALL;
    if ((rails & NX_GOV_RAIL_PAUSE_TEX_ANE) ||
        (s->fg_120_active && (present_margin_ms < 2.0f || s->fg_ane_miss_delta > 0u)) ||
        os_mp_eff ||
        fmv_eco) {
        admit &= ~NX_GOV_ANE_CLIENT_TEX;
    }
    if (fmv_eco && !s->fg_120_active) {
        admit &= ~NX_GOV_ANE_CLIENT_FG;
    }
    if ((rails & NX_GOV_RAIL_NDVE_STEP_ASIDE) ||
        (s->fg_120_active && s->fg_ane_miss_delta > 1u && !movie_on) ||
        survival) {
        admit &= ~NX_GOV_ANE_CLIENT_NDVE;
    }
    if ((rails & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) || survival) {
        admit &= ~NX_GOV_ANE_CLIENT_AUTOHDR;
    }

    uint32_t edr_cap = 0u;
    if (survival || th >= 3 || lp) {
        edr_cap = 320u;
    } else if (th >= 2) {
        edr_cap = 512u;
    } else if (th == 1) {
        edr_cap = (drs_out <= -25) ? 640u : 896u;
    }
    if (fmv_eco && (edr_cap == 0u || edr_cap > 448u)) {
        edr_cap = 448u;
    }

    uint32_t phase;
    if (t_gov_in_heartbeat) {
        phase = (survival || th >= 2) ? NX_GOV_PHASE_THERMAL_PRECOOL : NX_GOV_PHASE_LOADING_0FPS;
    } else if (survival || th >= 2) {
        phase = NX_GOV_PHASE_THERMAL_PRECOOL;
    } else if (movie_on) {
        phase = NX_GOV_PHASE_FMV_VIDEO;
    } else if (th >= 1 || g_gov.precool_active) {
        phase = NX_GOV_PHASE_THERMAL_PRECOOL;
    } else if (shield_flags != 0u) {
        phase = NX_GOV_PHASE_TRAVERSAL_BURST;
    } else {
        phase = NX_GOV_PHASE_STEADY_3D;
    }

    // 8. Proactive non-blocking system memory trim (>= 5 s cooldown), with 0 ms Tier 1->2 escalation, predictive slope guard, footprint guard, and OS pressure.
    uint32_t trim_tier_pub = 0u;
    int pred_trim = (s->avail_mb > 0u && s->avail_mb < 2500u && fp_slope_mb >= 24);
    int foot_trim = (s->footprint_mb >= 4500u && (s->avail_mb == 0u || s->avail_mb >= 1850u));
    if ((s->avail_mb > 0u && s->avail_mb < 2250u) || pred_trim || foot_trim || os_mp >= 1u) {
        uint32_t want_tier = (os_mp >= 2u || (s->avail_mb > 0u && s->avail_mb < 1830u)) ? 2u : 1u;
        trim_tier_pub = want_tier;
        int cooldown_elapsed = (g_gov.last_trim_ns == 0u) ||
                               (now_eff >= g_gov.last_trim_ns && (now_eff - g_gov.last_trim_ns) >= NX_GOV_TRIM_COOLDOWN_NS);
        int cooldown_ok = cooldown_elapsed ||
                          (os_mp >= 2u) ||
                          (want_tier > g_gov.last_trim_tier);
        if (cooldown_ok) {
            g_gov.last_trim_ns = now_eff;
            g_gov.last_trim_tier = want_tier;
            g_gov.trim_epoch++;
            g_gov.trims_fired++;
            fire_trim_tier = want_tier;
            if (os_mp >= 1u) {
                uint32_t exp_mp = os_mp;
                atomic_compare_exchange_strong_explicit(&dm_gov_telem_line_.os_mem_pressure, &exp_mp, 0u,
                                                        memory_order_acq_rel, memory_order_relaxed);
            }
        }
    } else if (g_gov.last_trim_tier > 0u &&
               now_eff >= g_gov.last_trim_ns &&
               (now_eff - g_gov.last_trim_ns) >= NX_GOV_TRIM_COOLDOWN_NS) {
        g_gov.last_trim_tier = 0u;
    }

    // 8b. Bowser Phase 11/13: Proactive Metal 4 MTLResidencySet Working-Set Shield (isolated from CPU RAM trim cooldown).
    if (g_gov.gpu_res_cooldown_ticks > 0u) {
        g_gov.gpu_res_cooldown_ticks--;
    }
    if (gpu_res_pm >= 860u) {
        uint32_t gpu_want_tier = (gpu_res_pm >= 940u) ? 2u : 1u;
        if (gpu_want_tier > trim_tier_pub) trim_tier_pub = gpu_want_tier;
        int gpu_escalate = (gpu_want_tier >= 2u && g_gov.gpu_res_last_tier < 2u);
        if (g_gov.gpu_res_cooldown_ticks == 0u || gpu_escalate) {
            g_gov.gpu_res_cooldown_ticks = 6u;
            g_gov.gpu_res_last_tier = gpu_want_tier;
            g_gov.gpu_res_trims++;
            fire_gpu_trim_tier = gpu_want_tier;
            if (fire_trim_tier == 0u) {
                g_gov.trim_epoch++;
                g_gov.trims_fired++;
            }
        }
    } else if (g_gov.gpu_res_cooldown_ticks == 0u) {
        g_gov.gpu_res_last_tier = 0u;
    }

    // Phase 9: Non-DRS Dynamic Host Scale Controller (1.50x <-> 1.25x <-> 1.00x) with dwell + hysteresis + RLS isolation.
    if (g_gov.host_scale_exog_ticks > 0u) g_gov.host_scale_exog_ticks--;
    if (!host_scale_elig) {
        g_gov.host_scale_step = 0u;
        g_gov.host_scale_down_streak = 0u;
        g_gov.host_scale_up_streak = 0u;
    } else if (!t_gov_in_heartbeat && !fmv_eco) {
        int hs_down_urgent = (th >= 2) || (s->avail_mb > 0u && s->avail_mb < 1850u);
        int hs_down_cond = hs_down_urgent ||
                           (th == 1 && (therm_pressure >= 0.62f || gpu_busy >= 0.72f || present_margin_ms < 1.5f)) ||
                           (therm_pressure >= 0.68f && gpu_busy >= 0.75f) ||
                           (!g_gov.clock_kick_hold_ticks && present_margin_ms < -0.8f && gpu_busy >= 0.82f && gpu_dvfs_eff < 2.1f) ||
                           (!g_gov.clock_kick_hold_ticks && fps_ratio > 0.05f && fps_ratio < 0.78f && present_margin_ms < -1.5f && gpu_dvfs_eff < 2.1f) ||
                           (s->footprint_mb >= 4800u && s->avail_mb < 2400u) ||
                           (s->avail_mb >= 1850u && s->avail_mb < 1950u);
        int hs_up_cond = (th == 0) && (!lp) && (!g_gov.precool_active) &&
                         (!g_gov.clock_kick_hold_ticks) &&
                         (therm_pressure < 0.38f) && (gpu_busy <= 0.56f) &&
                         (present_margin_ms >= 2.2f) &&
                         (s->footprint_mb < 4400u) &&
                         (s->avail_mb == 0u || s->avail_mb >= 2350u);
        if (hs_down_cond) {
            g_gov.host_scale_up_streak = 0u;
            if (g_gov.host_scale_step < 2u) {
                if (g_gov.host_scale_down_streak < 200u) g_gov.host_scale_down_streak++;
                uint8_t req_ticks = hs_down_urgent ? 2u : 4u;
                int dwell_ok = (g_gov.last_host_scale_ns == 0u) ||
                               (now_eff >= g_gov.last_host_scale_ns &&
                                (now_eff - g_gov.last_host_scale_ns) >= UINT64_C(5000000000));
                if (g_gov.host_scale_down_streak >= req_ticks && dwell_ok) {
                    g_gov.host_scale_step++;
                    g_gov.host_scale_down_streak = 0u;
                    g_gov.last_host_scale_ns = now_eff;
                    g_gov.host_scale_exog_ticks = 2u;
                }
            } else {
                g_gov.host_scale_down_streak = 0u;
            }
        } else if (hs_up_cond) {
            g_gov.host_scale_down_streak = 0u;
            if (g_gov.host_scale_step > 0u) {
                if (g_gov.host_scale_up_streak < 200u) g_gov.host_scale_up_streak++;
                int dwell_ok = (g_gov.last_host_scale_ns == 0u) ||
                               (now_eff >= g_gov.last_host_scale_ns &&
                                (now_eff - g_gov.last_host_scale_ns) >= UINT64_C(8000000000));
                if (g_gov.host_scale_up_streak >= 16u && dwell_ok) {
                    g_gov.host_scale_step--;
                    g_gov.host_scale_up_streak = 0u;
                    g_gov.last_host_scale_ns = now_eff;
                    g_gov.host_scale_exog_ticks = 2u;
                }
            } else {
                g_gov.host_scale_up_streak = 0u;
            }
        } else {
            g_gov.host_scale_down_streak = 0u;
            g_gov.host_scale_up_streak = 0u;
        }
    } else {
        g_gov.host_scale_down_streak = 0u;
        g_gov.host_scale_up_streak = 0u;
    }

    // ProMotion VRR Intermediate Cadence (48/40 Hz) when genuine thermal pressure or Low Power Mode
    // prevents holding 60 Hz cleanly on 60 fps titles (base_target_fps prevents self-wiping once active).
    // Excluded while FrameGen 120 is active; clears cleanly on thermal/load recovery so stale constraints never linger.
    if (g_gov.vrr_exog_ticks > 0u) g_gov.vrr_exog_ticks--;
    uint32_t prev_vrr_hz = g_gov.vrr_target_hz;
    int vrr_inhibit = dm_gov_vrr_inhibited();
    if (!vrr_inhibit && !s->fg_120_active && !t_gov_in_heartbeat && !fmv_eco && base_target_fps >= 55.0f && base_target_fps <= 65.0f) {
        int vrr_40 = (th >= 2) || ((th >= 1 || lp) && therm_pressure >= 0.88f);
        int vrr_48 = !vrr_40 && ((th >= 1 && therm_pressure >= 0.72f) || lp);
        if (host_scale_elig && g_gov.host_scale_step < 2u && th < 2) {
            vrr_40 = 0;
            vrr_48 = 0;
        }
        if (vrr_40 || vrr_48) {
            g_gov.vrr_lo_streak = 0u;
            if (g_gov.vrr_hi_streak < 100u) g_gov.vrr_hi_streak++;
            if (g_gov.vrr_hi_streak >= 4u) {
                uint32_t want_hz = vrr_40 ? 40u : 48u;
                if (g_gov.vrr_target_hz == 0u || want_hz < g_gov.vrr_target_hz) {
                    g_gov.vrr_target_hz = want_hz;
                }
            }
        } else {
            g_gov.vrr_hi_streak = 0u;
            int cool_clear = (th == 0 && therm_pressure < 0.45f && (gpu_dvfs_eff < 1.45f || gpu_busy < 0.68f));
            int eased_clear = (!lp && ((th == 0 && therm_pressure < 0.58f && gpu_busy < 0.64f) ||
                                       (th == 1 && therm_pressure < 0.52f && gpu_busy < 0.58f && present_margin_ms >= 2.0f)));
            if (g_gov.vrr_target_hz != 0u && (cool_clear || eased_clear)) {
                if (g_gov.vrr_lo_streak < 100u) g_gov.vrr_lo_streak++;
                uint8_t need = cool_clear ? 8u : 12u;
                if (g_gov.vrr_lo_streak >= need) {
                    g_gov.vrr_target_hz = 0u;
                    g_gov.vrr_lo_streak = 0u;
                }
            } else {
                g_gov.vrr_lo_streak = 0u;
            }
        }
    } else {
        g_gov.vrr_hi_streak = 0u;
        g_gov.vrr_lo_streak = 0u;
        g_gov.vrr_target_hz = 0u;
    }
    if (g_gov.vrr_target_hz != prev_vrr_hz) {
        g_gov.vrr_exog_ticks = 2u;
    }

    // Atomic lock-free publication into 128 B dm_gov_ctrl_line_ (bump seq last with release).
    int32_t reward_q10 = (int32_t)lroundf(gov_clampf(reward, -16.0f, 16.0f) * 1024.0f);
    uint32_t norm_q10 = (uint32_t)lroundf(gov_clampf(online_norm * 1024.0f, 0.0f, 65535.0f));
    float period_ms = (eff_target_fps > 1.0f) ? (1000.0f / eff_target_fps) : 16.6667f;
    float qb_margin_req = fminf(5.0f, 0.30f * period_ms);
    int quality_boost = (!t_gov_in_heartbeat && th == 0 && !lp && !g_gov.precool_active && !fmv_eco && !survival &&
                         !s->fg_120_active && shield_flags == 0u && gpu_busy <= 0.48f &&
                         (soc_watts <= 0.0f || soc_watts <= 0.7273f * w_env) &&
                         present_margin_ms >= qb_margin_req &&
                         (s->footprint_mb < 3800u) &&
                         (s->avail_mb == 0u || s->avail_mb >= 2400u) &&
                         (gpu_res_pm < 860u));
    uint32_t ah_cadence = (th >= 1 || g_gov.precool_active || fmv_eco || survival ||
                           s->fg_120_active || shield_flags != 0u ||
                           gpu_busy > 0.60f || soc_watts > 0.9091f * w_env) ? 4u : 2u;
    if (!g_gov.ah_step_aside_held && present_margin_ms < -0.5f) {
        ah_cadence = (present_margin_ms < -1.0f) ? 8u : 4u;
    } else if (quality_boost) {
        ah_cadence = 1u | NX_GOV_AHC_QUALITY_BOOST;
    }
    if (pcore_floor) {
        ah_cadence |= NX_GOV_AHC_PCORE_FLOOR;
    }
    if (steady_env_ok && g_gov.steady_ticks >= 12u) {
        ah_cadence |= NX_GOV_AHC_STEADY_1HZ;
    }
    if (g_gov.vrr_target_hz > 0u) {
        ah_cadence |= ((g_gov.vrr_target_hz & 0xFFu) << NX_GOV_AHC_CADENCE_SHIFT);
    }
    ah_cadence |= ((uint32_t)(g_gov.host_scale_step & 0x3u) << NX_GOV_AHC_HOST_SCALE_SHIFT);
    {
        uint32_t av_mb = atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
        int32_t fp_slp = atomic_load_explicit(&dm_gov_telem_line_.fp_slope_mb, memory_order_relaxed);
        uint32_t os_mp_t = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed);
        uint32_t os_mph_t = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
        uint32_t pulse_t = atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed);
        uint32_t pre_ramp_t = atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 0x7u;
        int burst_allow = (rescue_out < 2500000) && (rt_out > -15) &&
                          (av_mb == 0u || av_mb >= 1800u) && (fp_slp < 64) &&
                          (os_mp_t == 0u) && ((os_mph_t & NX_GOV_OS_MP_HOLD_BIT) == 0u);
        int burst_on = burst_allow &&
                       (((shield_flags & (NX_GOV_SHIELD_BURST_BOOST | NX_GOV_SHIELD_PRE_RAMP)) != 0u) ||
                        pulse_t != 0u || pre_ramp_t != 0u);
        if (burst_allow) ah_cadence |= NX_GOV_AHC_BURST_ALLOW;
        if (burst_on) ah_cadence |= NX_GOV_AHC_BURST_BOOST;
    }
    int32_t therm_p_q10 = (int32_t)lroundf(gov_clampf(therm_pressure * 1024.0f, 0.0f, 1024.0f));
    g_gov.pub_seq++;
    g_gov.prev_restrictive = (drs_out <= -25 || rt_out <= -5 || spin_out < 96) ? 1u : 0u;
    if (g_gov.focus_cooldown_ticks > 0u) g_gov.focus_cooldown_ticks--;

    atomic_store_explicit(&dm_gov_ctrl_line_.spin_q8, spin_out, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rescue_ns, rescue_out, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.poll_ns, poll_out, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rec_free_cap, rec_cap, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, rt_out, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, drs_out, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rail_flags, rails, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trim_tier, trim_tier_pub, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trim_epoch, g_gov.trim_epoch, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cold_sleep, 0u, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_used, ane_used, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.rollbacks, g_gov.rollbacks, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.evals, g_gov.evals, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.reward_q10, reward_q10, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.online_norm_q10, norm_q10, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cold_evals, g_gov.cold_evals, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_evals, g_gov.ane_evals, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.cpu_evals, g_gov.cpu_evals, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.trims_fired, g_gov.trims_fired, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.shield_flags, shield_flags, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.shields_fired, g_gov.shields_fired, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.phase, phase, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.edr_cap_q8, edr_cap, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.ane_admit_mask, admit, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.heartbeats, g_gov.heartbeats, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.pre_ramps, g_gov.pre_ramps, memory_order_relaxed);
    gov_publish_ahc_safe(ah_cadence);
    atomic_store_explicit(&dm_gov_ctrl_line_.scene_bucket, cur_bucket, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, therm_p_q10, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.gpu_res_trims, g_gov.gpu_res_trims, memory_order_relaxed);
    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_release);
    atomic_store_explicit(&dm_gov_ctrl_line_.seq, g_gov.pub_seq, memory_order_release);

    // Compact 4.0 s [bowser-win] trace line for real-gameplay offline training (skipped on heartbeat/cold-sleep/unlogged).
    if (!t_gov_in_heartbeat && g_gov.title_id != 0u && dm_log) {
        g_gov.win_log_ticks++;
        if (g_gov.win_log_ticks >= 16u) {
            static const char k_hex[] = "0123456789abcdef";
            char hex_x32[NX_GOV_CHANNELS * NX_GOV_WINDOW * 2 + 1];
            for (int k = 0; k < NX_GOV_CHANNELS * NX_GOV_WINDOW; k++) {
                float fv = gov_clampf(gov_f16_to_f32(in_bc1s_f16[k]), 0.0f, 1.0f);
                uint32_t q8 = (uint32_t)lroundf(fv * 255.0f);
                if (q8 > 255u) q8 = 255u;
                hex_x32[k * 2 + 0] = k_hex[(q8 >> 4) & 0xFu];
                hex_x32[k * 2 + 1] = k_hex[q8 & 0xFu];
            }
            hex_x32[NX_GOV_CHANNELS * NX_GOV_WINDOW * 2] = '\0';
            g_gov.win_log_ticks = 0u;
            snprintf(win_trace_line, sizeof win_trace_line,
                     "[bowser-win] tid=%016llx ev=%u th=%d lp=%d fg=%u fps=%.1f/%.1f mg=%.2f pclk=%.2f w=%.2f r=%+.2f dm=%u au=%u tr=%u bkt=%u x32=%s",
                     (unsigned long long)g_gov.title_id, (unsigned)g_gov.evals, (int)th, lp,
                     (unsigned)(s->fg_120_active ? 1u : 0u), (double)fps, (double)eff_target_fps,
                     (double)present_margin_ms, (double)pclk_ratio_eff, (double)soc_watts_norm,
                     (double)reward, (unsigned)s->acq_dem_delta, (unsigned)underrun_delta,
                     (unsigned)(fire_trim_tier > fire_gpu_trim_tier ? fire_trim_tier : fire_gpu_trim_tier),
                     (unsigned)cur_bucket, hex_x32);
        }
    }

    gov_unlock();

    // Non-blocking external callbacks dispatched strictly outside the internal lock.
    if (win_trace_line[0] != '\0' && dm_log) dm_log("%s", win_trace_line);
    if (save_req) gov_dispatch_io(save_req, gov_cache_save_worker);
    uint32_t mtl_trim_tier = (fire_gpu_trim_tier > fire_trim_tier) ? fire_gpu_trim_tier : fire_trim_tier;
    if (mtl_trim_tier > 0u && mtl_gov_request_trim) {
        mtl_gov_request_trim((int)mtl_trim_tier);
    }
    if (fire_trim_tier > 0u) {
        if (nvn_hyper_gov_trim) nvn_hyper_gov_trim(fire_trim_tier >= 2u ? 6 : 5);
        if (dm_uemalloc_trim) dm_uemalloc_trim((int)fire_trim_tier);
        if (dm_movie_memory_pressure) dm_movie_memory_pressure((int)fire_trim_tier);
        if (fire_trim_tier >= 2u) {
            if (dm_bigstack_note_tier2_trim) dm_bigstack_note_tier2_trim();
#if defined(__APPLE__)
            dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), NULL, gov_async_fs_trim);
#else
            gov_async_fs_trim(NULL);
#endif
        }
    }
}

void dm_gov_heartbeat_nopresent(uint64_t now_ns, uint32_t avail_mb, uint32_t footprint_mb, int th, int lp) {
    gov_lock();
    g_gov.heartbeats++;
    gov_unlock();
    if (atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed) < 0) {
        atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, 2000, memory_order_relaxed);
    }
    atomic_store_explicit(&dm_gov_telem_line_.present_margin_min_us, INT32_MAX, memory_order_relaxed);

    dm_gov_sample_t samp;
    memset(&samp, 0, sizeof samp);
    samp.now_ns = now_ns;
    samp.avail_mb = avail_mb;
    samp.footprint_mb = footprint_mb;
    samp.thermal_level = (uint8_t)gov_clampi((int32_t)th, 0, 3);
    samp.low_power = lp ? 1u : 0u;
    samp.fps = 0.0f;
    samp.target_fps = 0.0f;
    samp.pclk_ghz = 1.0f;
    samp.pclk_max_ghz = 1.0f;
    samp.present_margin_ms = 3.5f;
    samp.drs_scale = 1.0f;
    samp.gpu_dvfs_ratio = 1.0f;

    t_gov_in_heartbeat = 1;
    dm_gov_tick_250ms(&samp);
    t_gov_in_heartbeat = 0;
}
