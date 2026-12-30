// Platform-wide Safety-Shielded ANE / Core AI Hyper-Governor ABI (Wave 54).
// 128-byte cache-line isolated lock-free control & telemetry bus (dm_gov_ctrl_line_, dm_gov_telem_line_).
// Zero-init passthrough guarantee: when active == 0 (cold sleep, unlinked standalone test, or disabled),
// every inline actuator helper returns the exact untouched Wave 53 baseline value.
#ifndef NX_DM_GOV_H
#define NX_DM_GOV_H 1

#include <limits.h>
#include <stdatomic.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Rail routing bitmask published into dm_gov_ctrl_line_.rail_flags.
// Hard rule: never overrides explicit user environment pins (DM_*=0 / DM_*=...).
enum {
    NX_GOV_RAIL_PREFER_ANE          = 1u << 0, // Steer unset FrameGen/AutoHDR/NDVE to < 0.2 W ANE under GPU/thermal load
    NX_GOV_RAIL_SUPPRESS_GPU_ML     = 1u << 1, // Suppress ~2 W GPU MPP/ML flow on tight 120 Hz or > 82% GPU load
    NX_GOV_RAIL_AUTOHDR_STEP_ASIDE  = 1u << 2, // Step AutoHDR aside to 0-cost analytical fs_edr on late present / low RAM
    NX_GOV_RAIL_NDVE_STEP_ASIDE     = 1u << 3, // Step NDVE aside from 92 MB GPU U-Net to 1-pass MetalFX under load
    NX_GOV_RAIL_PAUSE_TEX_ANE       = 1u << 4, // Pause upload-time tex_ane while 120 Hz FrameGen ANE is contended or low RAM
};

// Traversal / shader-compile Hitch Shield bitmask published into dm_gov_ctrl_line_.shield_flags (Wave 56).
// Kept separate from rail_flags (0x00..0x1F) so hard W54 rail bitmask invariants stay untouched.
enum {
    NX_GOV_SHIELD_BURST_BOOST    = 1u << 0, // Pre-stage RT budget & tighter rescue during compile/streaming bursts
    NX_GOV_SHIELD_DEFER_SWEEPS   = 1u << 1, // Defer non-urgent idle ghost/shared/RT_DEAD sweeps during active bursts
    NX_GOV_SHIELD_COMPILE_STORM  = 1u << 2, // Active PSO/library compilation storm detected
    NX_GOV_SHIELD_PRE_RAMP       = 1u << 3, // Predictive pre-ramp before streaming/topology surge hits frame time (Wave 59)
};

// Workload phase classification published into dm_gov_ctrl_line_.phase (Wave 57).
enum {
    NX_GOV_PHASE_PASSTHROUGH     = 0u,
    NX_GOV_PHASE_COLD_UI         = 1u,
    NX_GOV_PHASE_STEADY_3D       = 2u,
    NX_GOV_PHASE_TRAVERSAL_BURST = 3u,
    NX_GOV_PHASE_LOADING_0FPS    = 4u,
    NX_GOV_PHASE_FMV_VIDEO       = 5u,
    NX_GOV_PHASE_THERMAL_PRECOOL = 6u,
};

// 5-client ANE admission bitmask published into dm_gov_ctrl_line_.ane_admit_mask (Wave 57).
// Bowser (#1) is always admitted; bits 0..3 arbitrate FrameGen (#2) > AutoHDR (#3) > NDVE (#4) > tex_ane (#5).
enum {
    NX_GOV_ANE_CLIENT_FG      = 1u << 0,
    NX_GOV_ANE_CLIENT_AUTOHDR = 1u << 1,
    NX_GOV_ANE_CLIENT_NDVE    = 1u << 2,
    NX_GOV_ANE_CLIENT_TEX     = 1u << 3,
    NX_GOV_ANE_ADMIT_ALL      = 0x0Fu,
};

// Upper-bit flags packed into dm_gov_ctrl_line_.ah_cadence (low byte 0xFFu is AutoHDR cadence 1/2/4/8; Wave 60/61/62).
// Bits 16..23 carry optional ProMotion VRR intermediate cadence target Hz (0 = default, 40 or 48).
// Bits 24..25 carry optional non-DRS Bowser dynamic host scale step (0 = ceiling, 1 = mid 1.25x, 2 = 1.00x).
enum {
    NX_GOV_AHC_DIV_MASK      = 0xFFu,
    NX_GOV_AHC_QUALITY_BOOST = 1u << 8,
    NX_GOV_AHC_PCORE_FLOOR   = 1u << 9,
    NX_GOV_AHC_STEADY_1HZ    = 1u << 10,
    NX_GOV_AHC_BURST_BOOST   = 1u << 11, // Precomputed dm_gov_burst_boost_active_(0) bit
    NX_GOV_AHC_BURST_ALLOW   = 1u << 12, // Precomputed safety gate allowing sub-tick burst_boost arming
    NX_GOV_AHC_CADENCE_SHIFT = 16u,
    NX_GOV_AHC_CADENCE_MASK  = 0xFFu << 16,
};
#define NX_GOV_AHC_DIV_MASK      NX_GOV_AHC_DIV_MASK
#define NX_GOV_AHC_QUALITY_BOOST NX_GOV_AHC_QUALITY_BOOST
#define NX_GOV_AHC_PCORE_FLOOR   NX_GOV_AHC_PCORE_FLOOR
#define NX_GOV_AHC_STEADY_1HZ    NX_GOV_AHC_STEADY_1HZ
#define NX_GOV_AHC_BURST_BOOST   NX_GOV_AHC_BURST_BOOST
#define NX_GOV_AHC_BURST_ALLOW   NX_GOV_AHC_BURST_ALLOW
#define NX_GOV_AHC_CADENCE_SHIFT NX_GOV_AHC_CADENCE_SHIFT
#define NX_GOV_AHC_CADENCE_MASK  NX_GOV_AHC_CADENCE_MASK
#define NX_GOV_CADENCE_API       1
#define NX_GOV_HOST_SCALE_API       1
#define NX_GOV_AHC_HOST_SCALE_SHIFT 24u
#define NX_GOV_AHC_HOST_SCALE_MASK  (0x3u << NX_GOV_AHC_HOST_SCALE_SHIFT)

// Bit layout packed into dm_gov_telem_line_.os_mp_hold (Wave 58/61/62):
// bit 0 = sticky OS memory pressure hold;
// bits 20..23 = non-DRS host scale telemetry (bit 20 = eligible, bit 21 = transition latch, bits 22..23 = cur_step);
// bit 24 = VRR 48/40 Hz cadence inhibit; bit 25 = dedicated-ANE Auto-HDR active; bit 26 = clock_kick hold pulse.
// Audio RT telemetry (load_q8, spatial_tier, surr_active) is isolated in dm_gov_telem_line_.audio_rt_telem (zero CAS contention).
enum {
    NX_GOV_OS_MP_HOLD_BIT   = 1u << 0,
    NX_GOV_AUDIO_LOAD_SHIFT = 8u,
    NX_GOV_AUDIO_LOAD_MASK  = 0xFFu << 8,
    NX_GOV_AUDIO_TIER_SHIFT = 16u,
    NX_GOV_AUDIO_TIER_MASK  = 0x3u << 16,
    NX_GOV_AUDIO_SURR_BIT   = 1u << 18,
    NX_GOV_AUDIO_TELEM_MASK = 0xFFF00u,
};
#define NX_GOV_OS_MP_HOLD_BIT   NX_GOV_OS_MP_HOLD_BIT
#define NX_GOV_AUDIO_LOAD_SHIFT NX_GOV_AUDIO_LOAD_SHIFT
#define NX_GOV_AUDIO_LOAD_MASK  NX_GOV_AUDIO_LOAD_MASK
#define NX_GOV_AUDIO_TIER_SHIFT NX_GOV_AUDIO_TIER_SHIFT
#define NX_GOV_AUDIO_TIER_MASK  NX_GOV_AUDIO_TIER_MASK
#define NX_GOV_AUDIO_SURR_BIT   NX_GOV_AUDIO_SURR_BIT
#define NX_GOV_AUDIO_TELEM_MASK NX_GOV_AUDIO_TELEM_MASK
#define NX_GOV_AUDIO_RT_TELEM   1
#define NX_GOV_HOST_SCALE_ELIG_BIT  (1u << 20)
#define NX_GOV_HOST_SCALE_TRANS_BIT (1u << 21)
#define NX_GOV_HOST_SCALE_CUR_SHIFT 22u
#define NX_GOV_HOST_SCALE_CUR_MASK  (0x3u << NX_GOV_HOST_SCALE_CUR_SHIFT)
#define NX_GOV_OS_VRR_INHIBIT_BIT   (1u << 24)
#define NX_GOV_OS_AUTOHDR_ANE_BIT   (1u << 25)
#define NX_GOV_OS_CLOCK_KICK_BIT    (1u << 26)

// Bowser Phase 11: Live Metal 4 MTLResidencySet working-set telemetry & governance (Wave 64).
// Bit layout packed into dm_gov_telem_line_.gpu_res_packed:
// bits 0..15 = gpu_res_pm [0..4095] permille of recommendedMaxWorkingSetSize; bits 16..31 = gpu_sync_stalls [0..65535].
#define NX_GOV_PHASE11_API          1
#define NX_GOV_GPU_RES_PM_MASK      0xFFFFu
#define NX_GOV_GPU_RES_PM_MAX       4095u
#define NX_GOV_GPU_SYNC_SHIFT       16u

// Bowser Phase 13: Feature parity, real-log training trace, zero-stall ANE bridge,
// anti-windup RLS, and window-min present-margin generation tracking.
#define NX_GOV_PHASE13_API          1

// Bowser Phase 12 (Wave 65): Exogenous audio-underrun RLS isolation & cool-device Auto-HDR hysteresis.
// - Every audio_underruns increment still grants 8-tick RT budget relief (rt_budget_delta_pct >= 0),
//   while silent/boot/loading queue underruns (unrestricted governor, audio_rt_load_q8 < 140,
//   rt_over_delta == 0, thermal == 0) isolate online RLS updates instead of wiping W_online.
// - At thermal == 0, !low_power, !survival, gpu_busy < 0.62, steady (non-transition), Auto-HDR
//   ah_late_streak uses -2.5 ms instead of -1.0 ms (hard <= -3.5 ms steady step-aside unchanged).

// Number of telemetry channels and temporal window depth for HyperGovAneNet BC1S [1, 16, 1, 32] -> [1, 12, 1, 1].
// Dual-horizon layout: [0..15] slow 2.0 s EMA (32 s soak horizon) | [16..31] fast 250 ms (4 s live window).
enum {
    NX_GOV_CHANNELS = 16,
    NX_GOV_FAST_WIN = 16,
    NX_GOV_SLOW_WIN = 16,
    NX_GOV_WINDOW   = 32,
    NX_GOV_LATENT   = 8,
    NX_GOV_ACTIONS  = 4,
    NX_GOV_OUT_DIM  = 12,
};

// 128 B cache-line isolated control block written at 4 Hz (250 ms) by hle_gov.c and read lock-free by hot paths.
typedef union dm_gov_ctrl_line {
    struct {
        _Atomic uint32_t seq;                 // Monotonic publication sequence
        _Atomic uint32_t active;              // 0 = passthrough / cold sleep; 1 = shielded governor active
        _Atomic int32_t  spin_q8;             // [0..256] continuous Q8 spin multiplier (capped by hard thermal ceiling)
        _Atomic int32_t  rescue_ns;           // [900000..4500000] barrier rescue window (ns)
        _Atomic int32_t  poll_ns;             // [0..3000] ubc_poll_ns / rec_poll_ns WFET burst poll (ns)
        _Atomic int32_t  rec_free_cap;        // [16..64] record-block free-list cap
        _Atomic int32_t  rt_budget_delta_pct; // [-25..+20] delta around 2-P-core 145% RT aggregate budget
        _Atomic int32_t  drs_target_delta_pm; // [-130..+70] delta around 750 permille DRS GPU busy target
        _Atomic uint32_t rail_flags;          // NX_GOV_RAIL_* bitmask
        _Atomic uint32_t trim_tier;           // 0 = none, 1 = TRIM_FOOT, 2 = TRIM_LOW
        _Atomic uint32_t trim_epoch;          // Monotonic count of trim requests issued
        _Atomic uint32_t cold_sleep;          // 1 while sleeping at 0 Hz in cool/light steady state
        _Atomic uint32_t ane_used;            // 1 when latest inference came from CoreML ANE, 0 = C FP16 mirror
        _Atomic uint32_t rollbacks;           // Count of instant online-RLS safety rollbacks
        _Atomic uint32_t evals;               // Total governor evaluation ticks
        _Atomic int32_t  reward_q10;          // Latest delayed self-supervised reward (Q10)
        _Atomic uint32_t online_norm_q10;     // L2 norm of online RLS residual matrix W_online (Q10)
        _Atomic uint32_t cold_evals;          // Count of 0 Hz cold-sleep passthrough ticks
        _Atomic uint32_t ane_evals;           // Count of CoreML ANE inference ticks
        _Atomic uint32_t cpu_evals;           // Count of NEON/C FP16 mirror inference ticks
        _Atomic uint32_t trims_fired;         // Count of proactive Tier 1/2 memory trims fired
        _Atomic uint32_t shield_flags;        // NX_GOV_SHIELD_* bitmask (0 under thermal>=2 / LPM / low RAM / demotion)
        _Atomic uint32_t shields_fired;       // Monotonic count of traversal/compile hitch shield activations
        _Atomic uint32_t phase;               // NX_GOV_PHASE_* workload phase classifier (Wave 57)
        _Atomic uint32_t edr_cap_q8;          // 0 = uncapped; else Q8 synthetic SDR->EDR headroom cap (e.g. 512=2.0x)
        _Atomic uint32_t ane_admit_mask;      // NX_GOV_ANE_CLIENT_* admission bitmask (0 treated as ADMIT_ALL)
        _Atomic uint32_t heartbeats;          // Monotonic count of 0-FPS loading-screen watchdog ticks
        _Atomic uint32_t pre_ramps;           // Monotonic count of predictive pre-ramp activations (Wave 59)
        _Atomic uint32_t ah_cadence;          // Dynamic AutoHdrGainNet cadence divisor (low byte: 0/1=1/1, 2=1/2, 4=1/4; bits 8-9: Phase 7 flags)
        _Atomic uint32_t scene_bucket;        // Active RLS scene topology context bucket (0..3)
        _Atomic int32_t  therm_pressure_q10;  // Leaky excess-watt + clock-droop thermal pressure [0..1024]
        _Atomic uint32_t gpu_res_trims;       // Monotonic count of GPU residency working-set proactive trims (Wave 64)
    };
    char pad[128];
} dm_gov_ctrl_line_t;

// 128 B cache-line isolated telemetry scratchpad written lock-free by present/ANE/memory subsystems.
typedef union dm_gov_telem_line {
    struct {
        _Atomic int32_t  present_margin_us;   // Latest display-link deadline margin (target_ts - GPUEndTime, us)
        _Atomic uint32_t avail_mb;            // Latest available RAM headroom (MiB; 0 if unknown)
        _Atomic uint32_t footprint_mb;        // Latest task phys_footprint (MiB; 0 if unknown)
        _Atomic uint32_t fg_ane_hits;         // Monotonic FrameGen ANE hit counter
        _Atomic uint32_t fg_ane_misses;       // Monotonic FrameGen ANE miss counter
        _Atomic uint8_t  fg_120_active;       // 1 while 120 Hz frame generation is actively presenting
        _Atomic uint8_t  ah_ane_inflight;     // 1 while AutoHDR ANE pass is in flight / active
        _Atomic uint8_t  ndve_ane_inflight;   // 1 while NDVE ANE movie enhancement inference is in flight (Wave 57)
        _Atomic uint8_t  movie_active;        // 1 while dm_movie_playing() is active
        _Atomic uint32_t tex_ane_inflight;    // Active upload-time tex_ane jobs
        _Atomic uint32_t rt_overruns;         // Monotonic aggregate RT worker overrun counter
        _Atomic uint32_t acq_demotions;       // Monotonic XNU RT POLICY_RR demotion counter
        _Atomic uint32_t wg_late_pm;          // Latest frame workgroup late rate (permille 0..1000)
        _Atomic uint32_t spin_waste_us;       // Sampled guest handoff/spin wait time per window (us)
        _Atomic uint32_t audio_underruns;     // Monotonic audio ring underrun / silence-fill counter
        _Atomic int32_t  fp_slope_mb;         // 250 ms phys_footprint slope (MiB/tick; >0 growing)
        _Atomic uint32_t pso_compiles;        // Monotonic PSO + MTLLibrary creation counter
        _Atomic uint32_t pso_inflight;        // Live background PSO compile queue count
        _Atomic uint32_t upload_kb;           // Monotonic texture/staging upload KiB
        _Atomic uint32_t zstd_reads;          // Monotonic RomFS Zstd/streaming decompress calls
        _Atomic uint32_t zstd_kb;             // Monotonic Zstd decompressed KiB
        _Atomic uint32_t hitch_max_gap_100us; // Max inter-present gap (0.1 ms) since last 250 ms tick
        _Atomic uint32_t burst_pulse;         // Sub-tick burst latch set on uncached PSO compile or >= 256 KiB Zstd read
        _Atomic uint32_t os_mem_pressure;     // Latest OS memory pressure level (0=normal, 1=warn, 2=critical/UIKit)
        _Atomic uint32_t os_mp_hold;          // 1 while sticky OS memory pressure hold is active (Wave 58)
        _Atomic uint32_t stream_win_kb;       // Sub-tick cumulative streaming bytes (KiB; RomFS/Oodle/Zstd + upload/4)
        _Atomic uint32_t pre_ramp_pulse;      // Sub-tick pre-ramp latch (bit 0: stream>=2048 KiB, bit 1: topology jump, bit 2: uncached PSO burst, bit 3: focus transition)
        _Atomic uint32_t topo_passes;         // Latest frame render-pass count
        _Atomic uint32_t topo_draws;          // Latest frame draw-call count
        _Atomic uint32_t topo_args_enc;       // Latest frame argument-block encodes
        _Atomic uint32_t pre_ramp_inhibit;    // 1 while pre-ramp pulses are inhibited (unsafe/pressure/cooldown)
        _Atomic uint32_t gpu_res_packed;      // bits 0..15: gpu_res_pm [0..4095] permille; bits 16..31: gpu_sync_stalls [0..65535]
        _Atomic uint32_t audio_rt_telem;      // Dedicated audio RT telemetry (load_q8, spatial_tier, surr_active); zero CAS contention
        _Atomic int32_t  present_margin_min_us; // Window-minimum display-link deadline margin (reset to INT32_MAX per tick)
        _Atomic uint32_t present_margin_gen;  // Monotonic sample generation for stale-margin detection
    };
    char pad[128];
} dm_gov_telem_line_t;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "dm_gov_ctrl_line_t must be 128 B");
_Static_assert(sizeof(dm_gov_telem_line_t) == 128, "dm_gov_telem_line_t must be 128 B");
#endif

#ifdef NX_DM_GOV_STRONG
_Alignas(128) dm_gov_ctrl_line_t dm_gov_ctrl_line_ __attribute__((used)) = {0};
_Alignas(128) dm_gov_telem_line_t dm_gov_telem_line_ __attribute__((used)) = {0};
#else
_Alignas(128) dm_gov_ctrl_line_t dm_gov_ctrl_line_ __attribute__((weak));
_Alignas(128) dm_gov_telem_line_t dm_gov_telem_line_ __attribute__((weak));
#endif

// 250 ms telemetry sample passed to dm_gov_tick_250ms().
typedef struct dm_gov_sample {
    uint64_t now_ns;
    float    gpu_busy;          // [0..2] normalized GPU busy share
    float    gpu_dvfs_ratio;    // >= 1.0 (1.0 = top clock, >= 1.5 = down-clocked, >= 2.3 = clock collapse)
    float    pclk_ghz;          // Measured P-core GHz (0 if unavailable)
    float    pclk_max_ghz;      // Session peak P-core GHz (0 if unavailable)
    float    cpu_starve;        // (run_ns - cpu_ns) / wall_ns runnable core-wait ratio
    float    soc_watts;         // Process power draw (Watts; 0 if unavailable)
    float    fps;               // Measured present FPS in window
    float    target_fps;        // Target FPS (30/40/60/120)
    float    present_margin_ms; // Display-link margin in ms (positive = early, negative = late)
    float    drs_scale;         // Current render scale factor [0.5..1.0]
    uint32_t avail_mb;          // Available RAM headroom (MiB; 0 if unknown)
    uint32_t footprint_mb;      // Process phys_footprint (MiB; 0 if unknown)
    uint32_t rt_over_delta;     // RT overrun events during window
    uint32_t acq_dem_delta;     // XNU RT demotions during window
    uint32_t wg_late_pm;        // Frame workgroup late rate (permille 0..1000)
    uint32_t fg_ane_miss_delta; // FrameGen ANE misses during window
    uint8_t  thermal_level;     // 0=Nominal, 1=Fair, 2=Serious, 3=Critical
    uint8_t  low_power;         // 1 if Low Power Mode / Battery Saver
    uint8_t  fg_120_active;     // 1 if 120 Hz FrameGen is actively running
    uint8_t  pcores;            // Host P-core count (e.g. 2 on A20 Pro, 12 on M4 Max)
    float    base_target_fps;   // Pre-VRR base target FPS (0 = default to target_fps)
} dm_gov_sample_t;

// Weak cross-TU hooks (safe no-ops when unlinked in standalone C/gfx unit tests).
#ifdef NX_DM_GOV_STRONG
int  dm_gov_linked(void);
void dm_gov_tick_250ms(const dm_gov_sample_t *s);
void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview);
void dm_gov_heartbeat_nopresent(uint64_t now_ns, uint32_t avail_mb, uint32_t footprint_mb, int th, int lp);
void dm_gov_note_lifecycle_pause(int paused);
void dm_gov_set_title_id(uint64_t title_id);
void dm_gov_reset_state(void);
void dm_gov_flush_cache(int sync);
#else
int  dm_gov_linked(void) __attribute__((weak));
void dm_gov_tick_250ms(const dm_gov_sample_t *s) __attribute__((weak));
void dm_gov_pretick_250ms(const dm_gov_sample_t *s_preview) __attribute__((weak));
void dm_gov_heartbeat_nopresent(uint64_t now_ns, uint32_t avail_mb, uint32_t footprint_mb, int th, int lp) __attribute__((weak));
void dm_gov_note_lifecycle_pause(int paused) __attribute__((weak));
void dm_gov_set_title_id(uint64_t title_id) __attribute__((weak));
void dm_gov_reset_state(void) __attribute__((weak));
void dm_gov_flush_cache(int sync) __attribute__((weak));
#endif
int  nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) __attribute__((weak));
int  nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) __attribute__((weak));
int  nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) __attribute__((weak));
int  nvn_hyper_gov_ane_is_rail_warm(void) __attribute__((weak));
void nvn_hyper_gov_ane_backdate_idle_for_test(uint64_t delta_ns) __attribute__((weak));
int  nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW], float out_y12[NX_GOV_OUT_DIM]) __attribute__((weak));
uint32_t nvn_hyper_gov_pkg_hash32(void) __attribute__((weak));
void nvn_hyper_gov_trim(int level) __attribute__((weak));
void mtl_gov_request_trim(int tier) __attribute__((weak));
void dm_uemalloc_trim(int level) __attribute__((weak));
void dm_movie_memory_pressure(int level) __attribute__((weak));
uint64_t dm_guest_file_trim_urgent(int urgent) __attribute__((weak));

// --- Lock-free telemetry publishers ---

static inline void dm_gov_note_present_margin_us(int32_t margin_us, uint32_t fg_120) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_store_explicit(&dm_gov_telem_line_.present_margin_us, margin_us, memory_order_relaxed);
    int32_t cur_min = atomic_load_explicit(&dm_gov_telem_line_.present_margin_min_us, memory_order_relaxed);
    while (margin_us < cur_min) {
        if (atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.present_margin_min_us, &cur_min,
                                                  margin_us, memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
    atomic_store_explicit(&dm_gov_telem_line_.fg_120_active, (uint8_t)(fg_120 ? 1u : 0u), memory_order_relaxed);
    atomic_fetch_add_explicit(&dm_gov_telem_line_.present_margin_gen, 1u, memory_order_relaxed);
}

static inline void dm_gov_try_arm_subtick_burst_(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return;
#endif
    uint32_t ahc = atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed);
    if ((ahc & NX_GOV_AHC_BURST_ALLOW) != 0u && (ahc & NX_GOV_AHC_BURST_BOOST) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_ctrl_line_.ah_cadence, NX_GOV_AHC_BURST_BOOST, memory_order_relaxed);
    }
}

static inline void dm_gov_note_memory_mb(uint32_t avail_mb, uint32_t footprint_mb) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed) != avail_mb) {
        atomic_store_explicit(&dm_gov_telem_line_.avail_mb, avail_mb, memory_order_relaxed);
    }
    if (atomic_load_explicit(&dm_gov_telem_line_.footprint_mb, memory_order_relaxed) != footprint_mb) {
        atomic_store_explicit(&dm_gov_telem_line_.footprint_mb, footprint_mb, memory_order_relaxed);
    }
    if (avail_mb > 0u && avail_mb < 1800u) {
#ifndef NX_DM_GOV_STRONG
        if (&dm_gov_ctrl_line_)
#endif
        {
            uint32_t clr = NX_GOV_AHC_BURST_ALLOW | NX_GOV_AHC_BURST_BOOST;
            if ((atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & clr) != 0u) {
                atomic_fetch_and_explicit(&dm_gov_ctrl_line_.ah_cadence, ~clr, memory_order_relaxed);
            }
        }
    }
}

static inline void dm_gov_note_fg_ane(uint32_t hits, uint32_t misses) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (atomic_load_explicit(&dm_gov_telem_line_.fg_ane_hits, memory_order_relaxed) != hits) {
        atomic_store_explicit(&dm_gov_telem_line_.fg_ane_hits, hits, memory_order_relaxed);
    }
    if (atomic_load_explicit(&dm_gov_telem_line_.fg_ane_misses, memory_order_relaxed) != misses) {
        atomic_store_explicit(&dm_gov_telem_line_.fg_ane_misses, misses, memory_order_relaxed);
    }
}

static inline void dm_gov_note_ah_ane(uint32_t inflight) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint8_t v = (uint8_t)(inflight ? 1u : 0u);
    if (atomic_load_explicit(&dm_gov_telem_line_.ah_ane_inflight, memory_order_relaxed) != v) {
        atomic_store_explicit(&dm_gov_telem_line_.ah_ane_inflight, v, memory_order_relaxed);
    }
}

static inline void dm_gov_note_tex_ane(uint32_t inflight) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (atomic_load_explicit(&dm_gov_telem_line_.tex_ane_inflight, memory_order_relaxed) != inflight) {
        atomic_store_explicit(&dm_gov_telem_line_.tex_ane_inflight, inflight, memory_order_relaxed);
    }
}

static inline void dm_gov_tex_ane_inc(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_fetch_add_explicit(&dm_gov_telem_line_.tex_ane_inflight, 1u, memory_order_acq_rel);
}

static inline void dm_gov_tex_ane_dec(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.tex_ane_inflight, memory_order_acquire);
    while (cur > 0u) {
        if (atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.tex_ane_inflight, &cur, cur - 1u,
                                                  memory_order_acq_rel, memory_order_acquire)) {
            break;
        }
    }
}

static inline void dm_gov_note_ndve_ane(uint32_t inflight) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint8_t v = (uint8_t)(inflight ? 1u : 0u);
    if (atomic_load_explicit(&dm_gov_telem_line_.ndve_ane_inflight, memory_order_relaxed) != v) {
        atomic_store_explicit(&dm_gov_telem_line_.ndve_ane_inflight, v, memory_order_relaxed);
    }
}

static inline void dm_gov_note_movie_active(uint32_t playing) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint8_t v = (uint8_t)(playing ? 1u : 0u);
    if (atomic_load_explicit(&dm_gov_telem_line_.movie_active, memory_order_relaxed) != v) {
        atomic_store_explicit(&dm_gov_telem_line_.movie_active, v, memory_order_relaxed);
    }
}

static inline void dm_gov_note_spin_waste_us(uint32_t us) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (us) atomic_fetch_add_explicit(&dm_gov_telem_line_.spin_waste_us, us, memory_order_relaxed);
}

static inline void dm_gov_note_os_memory_pressure(int level) {
    uint32_t lv = (level <= 0) ? 0u : (level >= 2 ? 2u : 1u);
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        if (lv == 0u) {
            if (atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed) != 0u) {
                atomic_store_explicit(&dm_gov_telem_line_.os_mem_pressure, 0u, memory_order_release);
            }
        } else {
            uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_acquire);
            for (;;) {
                if (cur > lv) break;
                if (atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.os_mem_pressure, &cur, lv,
                                                          memory_order_acq_rel, memory_order_acquire)) {
                    break;
                }
            }
        }
        // Bit 0 is sticky OS memory pressure hold (upgraded from atomic_store_explicit(&dm_gov_telem_line_.os_mp_hold, lv >= 1u ? 1u : 0u, memory_order_relaxed); to preserve bits 8..26 audio RT telemetry).
        uint32_t hold_cur = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
        if (lv >= 1u) {
            if ((hold_cur & NX_GOV_OS_MP_HOLD_BIT) == 0u) {
                atomic_fetch_or_explicit(&dm_gov_telem_line_.os_mp_hold, NX_GOV_OS_MP_HOLD_BIT, memory_order_relaxed);
            }
            if (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u) {
                atomic_store_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, 1u, memory_order_relaxed);
            }
        } else if ((hold_cur & NX_GOV_OS_MP_HOLD_BIT) != 0u) {
            atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold, ~NX_GOV_OS_MP_HOLD_BIT, memory_order_relaxed);
        }
    }
    if (lv >= 1u) {
#ifndef NX_DM_GOV_STRONG
        if (&dm_gov_ctrl_line_)
#endif
        {
            if ((atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed) & NX_GOV_SHIELD_DEFER_SWEEPS) != 0u) {
                atomic_fetch_and_explicit(&dm_gov_ctrl_line_.shield_flags, ~NX_GOV_SHIELD_DEFER_SWEEPS, memory_order_relaxed);
            }
            uint32_t clr = NX_GOV_AHC_BURST_ALLOW | NX_GOV_AHC_BURST_BOOST;
            if ((atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & clr) != 0u) {
                atomic_fetch_and_explicit(&dm_gov_ctrl_line_.ah_cadence, ~clr, memory_order_relaxed);
            }
        }
    }
}

static inline void dm_gov_note_streaming_bytes(uint64_t bytes) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t kb = (bytes > UINT64_MAX - 1023ull) ? UINT32_MAX : (uint32_t)((bytes + 1023ull) >> 10);
    if (!kb) return;
    uint32_t prev = atomic_fetch_add_explicit(&dm_gov_telem_line_.stream_win_kb, kb, memory_order_relaxed);
    if ((uint64_t)prev + (uint64_t)kb >= 2048ull &&
        atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u) {
        if ((atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 1u) == 0u) {
            atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 1u, memory_order_relaxed);
        }
        if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
            atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
        }
        dm_gov_try_arm_subtick_burst_();
    }
}

static inline void dm_gov_note_scene_topology(uint32_t passes, uint32_t draws, uint32_t args_enc, int shift_trigger) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (atomic_load_explicit(&dm_gov_telem_line_.topo_passes, memory_order_relaxed) != passes) {
        atomic_store_explicit(&dm_gov_telem_line_.topo_passes, passes, memory_order_relaxed);
    }
    if (atomic_load_explicit(&dm_gov_telem_line_.topo_draws, memory_order_relaxed) != draws) {
        atomic_store_explicit(&dm_gov_telem_line_.topo_draws, draws, memory_order_relaxed);
    }
    if (atomic_load_explicit(&dm_gov_telem_line_.topo_args_enc, memory_order_relaxed) != args_enc) {
        atomic_store_explicit(&dm_gov_telem_line_.topo_args_enc, args_enc, memory_order_relaxed);
    }
    if (shift_trigger &&
        atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u) {
        if ((atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 2u) == 0u) {
            atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 2u, memory_order_relaxed);
        }
        if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
            atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
        }
        dm_gov_try_arm_subtick_burst_();
    }
}

static inline void dm_gov_note_focus_transition(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if ((atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & (1u << 3)) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 1u << 3, memory_order_relaxed);
    }
}

static inline void dm_gov_note_audio_underrun(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_fetch_add_explicit(&dm_gov_telem_line_.audio_underruns, 1u, memory_order_relaxed);
}

static inline void dm_gov_note_audio_rt_telemetry(uint8_t load_q8, uint8_t spatial_tier, int surr_active) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t packed = (((uint32_t)load_q8) << NX_GOV_AUDIO_LOAD_SHIFT) |
                      (((uint32_t)(spatial_tier & 0x3u)) << NX_GOV_AUDIO_TIER_SHIFT) |
                      (surr_active ? NX_GOV_AUDIO_SURR_BIT : 0u);
    if (atomic_load_explicit(&dm_gov_telem_line_.audio_rt_telem, memory_order_relaxed) != packed) {
        atomic_store_explicit(&dm_gov_telem_line_.audio_rt_telem, packed, memory_order_relaxed);
    }
}

static inline uint8_t dm_gov_audio_rt_load_q8(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    return (uint8_t)((atomic_load_explicit(&dm_gov_telem_line_.audio_rt_telem, memory_order_relaxed) &
                      NX_GOV_AUDIO_LOAD_MASK) >> NX_GOV_AUDIO_LOAD_SHIFT);
}

static inline uint8_t dm_gov_audio_rt_spatial_tier(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    return (uint8_t)((atomic_load_explicit(&dm_gov_telem_line_.audio_rt_telem, memory_order_relaxed) &
                      NX_GOV_AUDIO_TIER_MASK) >> NX_GOV_AUDIO_TIER_SHIFT);
}

static inline int dm_gov_audio_rt_surr_active(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return (atomic_load_explicit(&dm_gov_telem_line_.audio_rt_telem, memory_order_relaxed) &
            NX_GOV_AUDIO_SURR_BIT) != 0u;
}

static inline void dm_gov_note_host_scale_state(int eligible, uint32_t cur_step, int transitioned) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t step = cur_step > 2u ? 2u : cur_step;
    uint32_t clr_mask = NX_GOV_HOST_SCALE_ELIG_BIT | NX_GOV_HOST_SCALE_CUR_MASK;
    uint32_t set_bits = (eligible ? NX_GOV_HOST_SCALE_ELIG_BIT : 0u) |
                        (step << NX_GOV_HOST_SCALE_CUR_SHIFT) |
                        (transitioned ? NX_GOV_HOST_SCALE_TRANS_BIT : 0u);
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
    for (;;) {
        uint32_t next = (cur & ~clr_mask) | set_bits;
        if (next == cur) break;
        if (atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.os_mp_hold, &cur, next,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static inline int dm_gov_host_scale_eligible(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return (atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) &
            NX_GOV_HOST_SCALE_ELIG_BIT) != 0u;
}

static inline uint32_t dm_gov_host_scale_cur_step(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    uint32_t s = (atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) &
                  NX_GOV_HOST_SCALE_CUR_MASK) >> NX_GOV_HOST_SCALE_CUR_SHIFT;
    return s > 2u ? 2u : s;
}

static inline int dm_gov_take_host_scale_transition(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    uint32_t prev = atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold,
                                              ~NX_GOV_HOST_SCALE_TRANS_BIT,
                                              memory_order_relaxed);
    return (prev & NX_GOV_HOST_SCALE_TRANS_BIT) != 0u;
}

static inline void dm_gov_note_vrr_inhibit(int inhibit) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
    if (inhibit) {
        if ((cur & NX_GOV_OS_VRR_INHIBIT_BIT) == 0u) {
            atomic_fetch_or_explicit(&dm_gov_telem_line_.os_mp_hold, NX_GOV_OS_VRR_INHIBIT_BIT, memory_order_relaxed);
        }
    } else if ((cur & NX_GOV_OS_VRR_INHIBIT_BIT) != 0u) {
        atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold, ~NX_GOV_OS_VRR_INHIBIT_BIT, memory_order_relaxed);
    }
}

static inline int dm_gov_vrr_inhibited(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return (atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) &
            NX_GOV_OS_VRR_INHIBIT_BIT) != 0u;
}

static inline void dm_gov_note_autohdr_ane(int active) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed);
    if (active) {
        if ((cur & NX_GOV_OS_AUTOHDR_ANE_BIT) == 0u) {
            atomic_fetch_or_explicit(&dm_gov_telem_line_.os_mp_hold, NX_GOV_OS_AUTOHDR_ANE_BIT, memory_order_relaxed);
        }
    } else if ((cur & NX_GOV_OS_AUTOHDR_ANE_BIT) != 0u) {
        atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold, ~NX_GOV_OS_AUTOHDR_ANE_BIT, memory_order_relaxed);
    }
}

static inline int dm_gov_autohdr_ane_active(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return (atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) &
            NX_GOV_OS_AUTOHDR_ANE_BIT) != 0u;
}

static inline void dm_gov_note_clock_kick(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if ((atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) & NX_GOV_OS_CLOCK_KICK_BIT) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_telem_line_.os_mp_hold, NX_GOV_OS_CLOCK_KICK_BIT, memory_order_relaxed);
    }
}

static inline int dm_gov_take_clock_kick(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    uint32_t prev = atomic_fetch_and_explicit(&dm_gov_telem_line_.os_mp_hold,
                                              ~NX_GOV_OS_CLOCK_KICK_BIT,
                                              memory_order_relaxed);
    return (prev & NX_GOV_OS_CLOCK_KICK_BIT) != 0u;
}

static inline void dm_gov_note_pso_compile(uint32_t inflight) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_fetch_add_explicit(&dm_gov_telem_line_.pso_compiles, 1u, memory_order_relaxed);
    if (atomic_load_explicit(&dm_gov_telem_line_.pso_inflight, memory_order_relaxed) != inflight) {
        atomic_store_explicit(&dm_gov_telem_line_.pso_inflight, inflight, memory_order_relaxed);
    }
    if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
        atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
    }
    if (inflight >= 2u &&
        atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u &&
        (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 4u) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 4u, memory_order_relaxed);
    }
    dm_gov_try_arm_subtick_burst_();
}

static inline void dm_gov_note_pso_inflight(uint32_t inflight) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    if (atomic_load_explicit(&dm_gov_telem_line_.pso_inflight, memory_order_relaxed) != inflight) {
        atomic_store_explicit(&dm_gov_telem_line_.pso_inflight, inflight, memory_order_relaxed);
    }
}

static inline void dm_gov_pso_async_begin(int demanded) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_fetch_add_explicit(&dm_gov_telem_line_.pso_inflight, 1u, memory_order_release) + 1u;
    if (demanded) {
        atomic_fetch_add_explicit(&dm_gov_telem_line_.pso_compiles, 1u, memory_order_relaxed);
        if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
            atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
        }
    }
    if (cur >= 2u &&
        atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u &&
        (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 4u) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 4u, memory_order_relaxed);
    }
    if (demanded) dm_gov_try_arm_subtick_burst_();
}

static inline void dm_gov_pso_async_end(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.pso_inflight, memory_order_acquire);
    while (cur > 0u &&
           !atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.pso_inflight, &cur, cur - 1u,
                                                   memory_order_acq_rel, memory_order_acquire)) {}
}

static inline void dm_gov_note_pso_compile_sync(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_fetch_add_explicit(&dm_gov_telem_line_.pso_compiles, 1u, memory_order_relaxed);
    if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
        atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
    }
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.pso_inflight, memory_order_acquire);
    if (cur >= 2u &&
        atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_inhibit, memory_order_relaxed) == 0u &&
        (atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed) & 4u) == 0u) {
        atomic_fetch_or_explicit(&dm_gov_telem_line_.pre_ramp_pulse, 4u, memory_order_relaxed);
    }
    dm_gov_try_arm_subtick_burst_();
}

static inline void dm_gov_note_upload_bytes(uint64_t bytes) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t kb = (bytes > UINT64_MAX - 1023ull) ? UINT32_MAX : (uint32_t)((bytes + 1023ull) >> 10);
    if (kb) atomic_fetch_add_explicit(&dm_gov_telem_line_.upload_kb, kb, memory_order_relaxed);
    if (bytes >= (2ull << 20)) {
        if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
            atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
        }
        dm_gov_try_arm_subtick_burst_();
    }
    dm_gov_note_streaming_bytes(bytes >> 2);
}

static inline void dm_gov_note_zstd_read(uint64_t bytes) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    atomic_fetch_add_explicit(&dm_gov_telem_line_.zstd_reads, 1u, memory_order_relaxed);
    uint32_t kb = (bytes > UINT64_MAX - 1023ull) ? UINT32_MAX : (uint32_t)((bytes + 1023ull) >> 10);
    if (kb) atomic_fetch_add_explicit(&dm_gov_telem_line_.zstd_kb, kb, memory_order_relaxed);
    if (bytes >= (256ull << 10)) {
        if (atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed) == 0u) {
            atomic_store_explicit(&dm_gov_telem_line_.burst_pulse, 1u, memory_order_relaxed);
        }
        dm_gov_try_arm_subtick_burst_();
    }
    dm_gov_note_streaming_bytes(bytes);
}

static inline void dm_gov_note_present_gap_100us(uint32_t gap_100us) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t cur = atomic_load_explicit(&dm_gov_telem_line_.hitch_max_gap_100us, memory_order_relaxed);
    while (gap_100us > cur) {
        if (atomic_compare_exchange_weak_explicit(&dm_gov_telem_line_.hitch_max_gap_100us, &cur, gap_100us,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            break;
        }
    }
}

static inline uint32_t dm_gov_avail_mb(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    return atomic_load_explicit(&dm_gov_telem_line_.avail_mb, memory_order_relaxed);
}

static inline int32_t dm_gov_fp_slope_mb(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return atomic_load_explicit(&dm_gov_telem_line_.fp_slope_mb, memory_order_relaxed);
}

static inline int32_t dm_gov_present_margin_us(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    return atomic_load_explicit(&dm_gov_telem_line_.present_margin_us, memory_order_relaxed);
}

static inline void dm_gov_note_gpu_residency(uint32_t res_pm, uint32_t sync_stalls) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return;
#endif
    uint32_t pm = res_pm > NX_GOV_GPU_RES_PM_MAX ? NX_GOV_GPU_RES_PM_MAX : res_pm;
    uint32_t st = sync_stalls > 65535u ? 65535u : sync_stalls;
    uint32_t packed = (pm & NX_GOV_GPU_RES_PM_MASK) | (st << NX_GOV_GPU_SYNC_SHIFT);
    if (atomic_load_explicit(&dm_gov_telem_line_.gpu_res_packed, memory_order_relaxed) != packed) {
        atomic_store_explicit(&dm_gov_telem_line_.gpu_res_packed, packed, memory_order_relaxed);
    }
}

static inline uint32_t dm_gov_gpu_res_permille(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    uint32_t pm = atomic_load_explicit(&dm_gov_telem_line_.gpu_res_packed, memory_order_relaxed) &
                  NX_GOV_GPU_RES_PM_MASK;
    return pm > NX_GOV_GPU_RES_PM_MAX ? NX_GOV_GPU_RES_PM_MAX : pm;
}

static inline uint32_t dm_gov_gpu_sync_stalls(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0u;
#endif
    return atomic_load_explicit(&dm_gov_telem_line_.gpu_res_packed, memory_order_relaxed) >>
           NX_GOV_GPU_SYNC_SHIFT;
}

// --- Deterministic Safety-Shielded Inline Actuator Readers ---
// Every reader preserves exact Wave 53 behavior whenever dm_gov_ctrl_line_.active == 0.

static inline int dm_gov_is_active(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0;
#endif
    return atomic_load_explicit(&dm_gov_ctrl_line_.active, memory_order_acquire) != 0u;
}

static inline uint64_t dm_gov_spin_scale_ns(uint64_t ns, int th) {
    if (th >= 2 || ns == 0) return 0;
    if (!dm_gov_is_active()) return th <= 0 ? ns : (ns >> 2);
    uint32_t cap_q8 = (th == 1) ? 64u : 256u;
    int32_t q8 = atomic_load_explicit(&dm_gov_ctrl_line_.spin_q8, memory_order_relaxed);
    if (q8 < 0) q8 = 0;
    if ((uint32_t)q8 > cap_q8) q8 = (int32_t)cap_q8;
    uint64_t q = (uint64_t)(uint32_t)q8;
    return ((ns >> 8) * q) + (((ns & 0xffull) * q) >> 8);
}

static inline int dm_gov_burst_boost_active_(int th) {
    if (th != 0) return 0;
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0;
#endif
    return (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) &
            NX_GOV_AHC_BURST_BOOST) != 0u;
}

static inline uint64_t dm_gov_rescue_ns(int th, uint64_t nominal_ns, uint64_t hot_ns) {
    if (th >= 2) return hot_ns;
    if (!dm_gov_is_active()) {
        if (th == 0 && dm_gov_burst_boost_active_(0) && nominal_ns >= 1050000ull) return 1050000ull;
        return nominal_ns;
    }
    int32_t r = atomic_load_explicit(&dm_gov_ctrl_line_.rescue_ns, memory_order_relaxed);
    if (r < 900000 || r > 4500000) return nominal_ns;
    if (th == 1 && (uint64_t)r < nominal_ns) return nominal_ns;
    if (th == 0 && dm_gov_burst_boost_active_(0) && nominal_ns >= 1050000ull && (uint64_t)r > 1050000ull) {
        r = 1050000;
    }
    return (uint64_t)r;
}

static inline uint64_t dm_gov_poll_ns(int th, uint64_t nominal_ns) {
    if (th >= 1) return 0;
    if (!dm_gov_is_active()) return nominal_ns;
    int32_t p = atomic_load_explicit(&dm_gov_ctrl_line_.poll_ns, memory_order_relaxed);
    if (p < 0) p = 0;
    if (p > 3000) p = 3000;
    return (uint64_t)p;
}

static inline int dm_gov_rec_free_cap(int nominal_cap) {
    if (!dm_gov_is_active()) return nominal_cap;
    int32_t c = atomic_load_explicit(&dm_gov_ctrl_line_.rec_free_cap, memory_order_relaxed);
    if (c < 16 || c > nominal_cap) return nominal_cap;
    return (int)c;
}

static inline int dm_gov_rt_budget_pct(int base_pct, int pcores, int env_pinned, int th) {
    if (env_pinned || base_pct <= 0 || pcores > 2) return base_pct;
    if (!dm_gov_is_active()) {
        if (th == 0 && dm_gov_burst_boost_active_(0)) {
            int pct = base_pct + 15;
            if (pct > 165) pct = 165;
            return pct;
        }
        return base_pct;
    }
    int32_t d = atomic_load_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, memory_order_relaxed);
    if (d < -25) d = -25;
    if (d > 20) d = 20;
    if (th == 0 && dm_gov_burst_boost_active_(0) && d < 15) d = 15;
    int pct = base_pct + (int)d;
    int hi = (th >= 2) ? 130 : (th == 1 ? 145 : 165);
    if (pct < 120) pct = 120;
    if (pct > hi) pct = hi;
    return pct;
}

static inline int dm_gov_drs_target_pm(int base_pm, int env_pinned) {
    if (env_pinned || base_pm <= 0 || !dm_gov_is_active()) return base_pm;
    int32_t d = atomic_load_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, memory_order_relaxed);
    if (d < -130) d = -130;
    if (d > 70) d = 70;
    int pm = base_pm + (int)d;
    if (pm < 620) pm = 620;
    if (pm > 820) pm = 820;
    return pm;
}

static inline int32_t dm_gov_drs_target_delta_pm(void) {
    if (!dm_gov_is_active()) return 0;
    return atomic_load_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, memory_order_relaxed);
}

static inline uint32_t dm_gov_rail_flags(void) {
    return dm_gov_is_active() ? atomic_load_explicit(&dm_gov_ctrl_line_.rail_flags, memory_order_relaxed) : 0u;
}

static inline int dm_gov_is_precooling(void) {
    if (!dm_gov_is_active()) return 0;
    uint32_t ph = atomic_load_explicit(&dm_gov_ctrl_line_.phase, memory_order_relaxed);
    if (ph == NX_GOV_PHASE_THERMAL_PRECOOL) return 1;
    if (atomic_load_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, memory_order_relaxed) >= 550) return 1;
    if (ph != NX_GOV_PHASE_PASSTHROUGH) return 0;
    return atomic_load_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, memory_order_relaxed) <= -25;
}

static inline uint32_t dm_gov_shield_flags(void) {
    return dm_gov_is_active() ? atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed) : 0u;
}

static inline int dm_gov_shield_defer_sweeps(void) {
    if (!dm_gov_is_active()) return 0;
    // Short-circuit on ctrl_line_.shield_flags before touching the contended telem_line_ cache line.
    if ((atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed) & NX_GOV_SHIELD_DEFER_SWEEPS) == 0u) {
        return 0;
    }
    uint32_t av = dm_gov_avail_mb();
    if (av > 0u && av < 1800u) return 0;
    if (dm_gov_fp_slope_mb() >= 64) return 0;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        if (atomic_load_explicit(&dm_gov_telem_line_.footprint_mb, memory_order_relaxed) >= 4096u) return 0;
        // Masked & 1u to ignore bits 8..26 audio RT telemetry (was atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) != 0u).
        if (atomic_load_explicit(&dm_gov_telem_line_.os_mem_pressure, memory_order_relaxed) >= 1u ||
            (atomic_load_explicit(&dm_gov_telem_line_.os_mp_hold, memory_order_relaxed) & NX_GOV_OS_MP_HOLD_BIT) != 0u) return 0;
        if ((atomic_load_explicit(&dm_gov_telem_line_.gpu_res_packed, memory_order_relaxed) & NX_GOV_GPU_RES_PM_MASK) >= 860u) return 0;
    }
    return 1;
}

static inline uint32_t dm_gov_phase_now(void) {
    return dm_gov_is_active() ? atomic_load_explicit(&dm_gov_ctrl_line_.phase, memory_order_relaxed) : NX_GOV_PHASE_PASSTHROUGH;
}

static inline int dm_gov_ane_admit(uint32_t client_bit) {
    if (!dm_gov_is_active()) return 1;
    uint32_t m = atomic_load_explicit(&dm_gov_ctrl_line_.ane_admit_mask, memory_order_relaxed);
    if (m == 0u) return 1;
    return (m & client_bit) != 0u;
}

static inline float dm_gov_edr_headroom_cap(float raw_hr, int src_hdr_kind) {
    if (src_hdr_kind > 0 || raw_hr <= 1.0f || !dm_gov_is_active()) return raw_hr;
    uint32_t cap_q8 = atomic_load_explicit(&dm_gov_ctrl_line_.edr_cap_q8, memory_order_relaxed);
    if (cap_q8 == 0u) return raw_hr;
    float cap = (float)cap_q8 / 256.0f;
    if (cap < 1.0f) cap = 1.0f;
    return raw_hr > cap ? cap : raw_hr;
}

static inline uint32_t dm_gov_autohdr_cadence(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 1u;
#endif
    if (atomic_load_explicit(&dm_gov_ctrl_line_.evals, memory_order_relaxed) == 0u) return 1u;
    uint32_t c = atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_DIV_MASK;
    if (c >= 8u) return 8u;
    if (c >= 4u) return 4u;
    if (c >= 2u) return 2u;
    return 1u;
}

static inline int dm_gov_quality_boost(void) {
    if (!dm_gov_is_active()) return 0;
    return (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_QUALITY_BOOST) != 0u;
}

static inline int dm_gov_pcore_floor(void) {
    if (!dm_gov_is_active()) return 0;
    return (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_PCORE_FLOOR) != 0u;
}

static inline int dm_gov_steady_1hz(void) {
    if (!dm_gov_is_active()) return 0;
    return (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_STEADY_1HZ) != 0u;
}

static inline uint32_t dm_gov_cadence_target_hz(void) {
    if (!dm_gov_is_active()) return 0u;
    return (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_CADENCE_MASK) >>
           NX_GOV_AHC_CADENCE_SHIFT;
}

static inline uint32_t dm_gov_host_scale_step(void) {
    if (!dm_gov_is_active()) return 0u;
    uint32_t s = (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) &
                  NX_GOV_AHC_HOST_SCALE_MASK) >> NX_GOV_AHC_HOST_SCALE_SHIFT;
    return s > 2u ? 2u : s;
}

static inline uint32_t dm_gov_pre_ramps(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0u;
#endif
    return atomic_load_explicit(&dm_gov_ctrl_line_.pre_ramps, memory_order_relaxed);
}

static inline uint32_t dm_gov_scene_bucket(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0u;
#endif
    return dm_gov_is_active() ? atomic_load_explicit(&dm_gov_ctrl_line_.scene_bucket, memory_order_relaxed) : 0u;
}

static inline int32_t dm_gov_therm_pressure_q10(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0;
#endif
    return dm_gov_is_active() ? atomic_load_explicit(&dm_gov_ctrl_line_.therm_pressure_q10, memory_order_relaxed) : 0;
}

static inline int dm_gov_is_cold_sleeping(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0;
#endif
    return atomic_load_explicit(&dm_gov_ctrl_line_.cold_sleep, memory_order_relaxed) != 0u;
}

static inline uint32_t dm_gov_gpu_res_trims(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0u;
#endif
    return atomic_load_explicit(&dm_gov_ctrl_line_.gpu_res_trims, memory_order_relaxed);
}

enum {
    NX_GOV_SPATIAL_FULL      = 0,
    NX_GOV_SPATIAL_LIGHT     = 1,
    NX_GOV_SPATIAL_BYPASS_2C = 2
};

static inline int dm_gov_spatial_audio_tier(int th, int low_power, int underrun_active) {
    if (th >= 2 || low_power > 0 || underrun_active > 0) return NX_GOV_SPATIAL_BYPASS_2C;
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return NX_GOV_SPATIAL_FULL;
#endif
    if (atomic_load_explicit(&dm_gov_ctrl_line_.active, memory_order_acquire) == 0u) return NX_GOV_SPATIAL_FULL;
    if (dm_gov_is_precooling() ||
        (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_PCORE_FLOOR) != 0u ||
        (atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed) & NX_GOV_SHIELD_COMPILE_STORM) != 0u ||
        dm_gov_audio_rt_load_q8() >= 185u) {
        return NX_GOV_SPATIAL_LIGHT;
    }
    return NX_GOV_SPATIAL_FULL;
}

static inline int dm_gov_spatial_audio_tier_rt(int th, int low_power, int underrun_active, uint8_t load_q8) {
    if (th >= 2 || low_power > 0 || underrun_active > 0) return NX_GOV_SPATIAL_BYPASS_2C;
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return NX_GOV_SPATIAL_FULL;
#endif
    if (atomic_load_explicit(&dm_gov_ctrl_line_.active, memory_order_acquire) == 0u) return NX_GOV_SPATIAL_FULL;
    if (load_q8 >= 185u ||
        dm_gov_is_precooling() ||
        (atomic_load_explicit(&dm_gov_ctrl_line_.ah_cadence, memory_order_relaxed) & NX_GOV_AHC_PCORE_FLOOR) != 0u ||
        (atomic_load_explicit(&dm_gov_ctrl_line_.shield_flags, memory_order_relaxed) & NX_GOV_SHIELD_COMPILE_STORM) != 0u) {
        return NX_GOV_SPATIAL_LIGHT;
    }
    return NX_GOV_SPATIAL_FULL;
}

#ifdef __cplusplus
}
#endif

#endif // NX_DM_GOV_H
