// Neural Auto-HDR (DM_AUTO_HDR=2 / neural): Metal 4.1 inline MPPTensorOpsConvolution2d
// + Core AI .mtlpackage fallback (DM_AUTOHDR_MPP=0) included by nvn_mtl.m right above present_pipeline.
//
// Exact 6-function interface contract with nvn_mtl.m (W48-1):
//   1. static int autohdr_neural_wanted(void);
//   2. static id<MTLTexture> autohdr_neural_encode(id<MTL4CommandBuffer> cb, MTLResourceID src_rid,
//                                                  NSUInteger src_w, NSUInteger src_h,
//                                                  const NSUInteger r[4], int live, int reuse_only,
//                                                  uint64_t *out_slot_seq);
//   3. static id<MTLTexture> autohdr_neural_reuse_tex(void);
//   4. static void autohdr_neural_note_done(uint64_t slot_seq);
//   5. static void autohdr_neural_release_idle(void);
//   6. static void autohdr_neural_trim(int bg);
//
// Switches: reads DM_AUTO_HDR, DM_PRESET (existing), DM_AUTOHDR_MPP (default 1; 0 forces Core AI .mtlpackage), and DM_AUTOHDR_ANE (default 1 on iPhone A20 Pro, 0 on Mac).

#include <stdatomic.h>
#ifndef DM_LINE
#include "../../host/dm_line.h"
#endif
#ifndef NX_DM_GOV_H
#include "../../host/dm_gov.h"
#endif
#include "nvn_autohdr_coreai_pkg.h"
#include "nvn_ane.h"

int dm_thermal_now(void);
int dm_low_power_now(void);
int nvn_heat_rung(void);
int front_env_copy(const char *name, char *out, size_t cap);

#ifndef NX_DM_THERMAL_LEVEL_LINE_DECLARED
#define NX_DM_THERMAL_LEVEL_LINE_DECLARED 1
typedef union { _Atomic int v; char pad[128]; } nx_thermal_level_line_t;
__attribute__((weak)) nx_thermal_level_line_t dm_thermal_level_line_ __attribute__((aligned(128), used)) = {0};
#endif
#ifndef NX_THERMAL_LEVEL_NOW_DEFINED
#define NX_THERMAL_LEVEL_NOW_DEFINED 1
static inline int nx_thermal_level_now(void) {
    int t = atomic_load_explicit(&dm_thermal_level_line_.v, memory_order_relaxed);
    if (t > 0) return t;
    return dm_thermal_now();
}
#endif

enum {
    AUTOHDR_GRID_W = 240,
    AUTOHDR_GRID_H = 135,
    AH_ANE_STRIDE  = 256,
    AUTOHDR_COARSE_W = (AUTOHDR_GRID_W + 3) / 4,
    AUTOHDR_COARSE_H = (AUTOHDR_GRID_H + 3) / 4,
    AUTOHDR_SLOTS  = 4,
    AUTOHDR_OFF_SLOT = AUTOHDR_SLOTS,
    AUTOHDR_TOTAL_SLOTS = AUTOHDR_SLOTS + 1,
    AUTOHDR_STAT_STRIDE = 64,
    AUTOHDR_PARAM_STRIDE = 64,
    AUTOHDR_DARK_MAX_GAIN_Q10 = 1065,  // <= 1.04x smoothed EDR gain at 3x headroom
    AUTOHDR_HOLD_MAX_FRAMES = 9u
};
static const uint64_t AUTOHDR_HOLD_MAX_NS = 150000000ull;   // 150 ms max hold from last valid map

typedef struct {
    float crop[4];       // (cx/tw, cy/th, cw/tw, ch/th)
    float clamp_uv[4];   // (min_u, min_v, max_u, max_v)
    uint32_t gw, gh;
    uint32_t ml_stride;
    uint32_t flags;      // bit 0: force_cut, bit 1: has_prev_stat, bit 2: src_is_linear (_sRGB view), bit 3: fuse_box
} autohdr_params_t;

typedef struct {
    uint32_t sum_luma_q10;
    uint32_t hi_pixels;
    uint32_t total_cnt;
    uint32_t max_gain_q10;
    uint32_t sum_hi_q10;
    uint32_t cut;
    uint32_t pad0;
    uint32_t pad1;
} autohdr_stat_t;

static os_unfair_lock g_ah_lk = OS_UNFAIR_LOCK_INIT;

// Compute / ML pipelines and samplers (compiled once per device)
static int g_ah_base_state;    // 0: uninit, 1: ready, 2: failed
static int g_ah_mpp_state;     // 0: uninit, 1: ready, 2: unavailable
static int g_ah_ml_state;      // 0: uninit, 1: ready, 2: unavailable
static id<MTLComputePipelineState> g_ah_pso_down;
static id<MTLComputePipelineState> g_ah_pso_box;
static id<MTLComputePipelineState> g_ah_pso_coarse;
static id<MTLComputePipelineState> g_ah_pso_smooth;
static id<MTLComputePipelineState> g_ah_pso_mpp;
static id<MTLComputePipelineState> g_ah_pso_ml_pack;
static id<MTLComputePipelineState> g_ah_pso_ml_apply;
static id<MTLSamplerState> g_ah_samp;
static id<MTL4ArgumentTable> g_ah_at[AUTOHDR_TOTAL_SLOTS];
static id<MTL4ArgumentTable> g_ah_ml_at[AUTOHDR_TOTAL_SLOTS];
static id<MTLBuffer> g_ah_mpp_wbuf;
static id<MTLLibrary> g_ah_ml_lib;
static id<MTL4MachineLearningPipelineState> g_ah_ml_pso;

// Resident scratch textures / ring / buffers (released by autohdr_neural_trim / autohdr_neural_release_idle)
static id<MTLTexture> g_ah_feat0;             // 240x135 RGBA16Float (~253 KB)
static id<MTLTexture> g_ah_box;               // 60x34 RGBA16Float (~16 KB precomputed 4x4 coarse box features)
static id<MTLTexture> g_ah_coarse;            // 60x34 RGBA16Float (~16 KB wide optical-bloom vs 2D-UI/portrait context)
static id<MTLTexture> g_ah_gain_raw;          // 240x135 RG16Float (~126 KB raw CNN output before plateau coherence)
static id<MTLTexture> g_ah_gain[2];           // 2-slot 240x135 RG16Float ring (~253 KB total)
static id<MTLTexture> g_ah_gain_off;          // dedicated offscreen RG16Float (allocated lazily when live==0)
static id<MTLBuffer> g_ah_stat_buf;           // 5 x 64 B shared AutoHdrStat ring (4 live + 1 offscreen)
static id<MTLBuffer> g_ah_param_buf;          // 5 x 64 B shared AutoHdrParams ring (4 live + 1 offscreen)
static id<MTLHeap> g_ah_ml_heap;
static id<MTLBuffer> g_ah_ml_in_buf[AUTOHDR_TOTAL_SLOTS];
static id<MTLBuffer> g_ah_ml_out_buf[AUTOHDR_TOTAL_SLOTS];
static id<MTLTensor> g_ah_ml_in_ten[AUTOHDR_TOTAL_SLOTS];
static id<MTLTensor> g_ah_ml_out_ten[AUTOHDR_TOTAL_SLOTS];
static NSUInteger g_ah_ml_stride;

// Wave 61: cached _sRGB views for RGBA8Unorm / BGRA8Unorm sources so autohdr_downsample uses hardware sRGB->linear decode
enum { AUTOHDR_SRGB_CACHE = 8 };
static __weak id<MTLTexture> g_ah_srgb_src[AUTOHDR_SRGB_CACHE];
static id<MTLTexture> g_ah_srgb_view[AUTOHDR_SRGB_CACHE];
static uint64_t g_ah_srgb_seq[AUTOHDR_SRGB_CACHE];
static int g_ah_srgb_rr;

// Live temporal, slot-completion & dark-skip state
static int g_ah_cur_ring;
static int g_ah_have_valid;
static int g_ah_has_prev_stat;
static int g_ah_prev_stat_slot;
static int g_ah_next_slot;
static int g_ah_force_cut = 1;
static int g_ah_in_dark_skip;
static uint32_t g_ah_dark_probe_cnt;
static uint64_t g_ah_live_frames;
static uint64_t g_ah_last_used_ns;
static uint64_t g_ah_seq = 0;
static uint64_t g_ah_slot_seq[AUTOHDR_SLOTS];
static uint64_t g_ah_slot_use_seq[AUTOHDR_SLOTS];
static _Atomic uint64_t g_ah_done_seq = 0;
static _Atomic int g_ah_trim_pending = 0;
static _Atomic int g_ah_native_hdr_active = 0;
static _Atomic uint32_t g_ah_native_hdr_streak = 0;
static _Atomic int g_ah_trim_drop_ane = 0;
DM_LINE(_Atomic uint64_t, g_ah_offscreen_inflight);
#define g_ah_offscreen_inflight (g_ah_offscreen_inflight_line_.g_ah_offscreen_inflight)
#define NX_AUTOHDR_OFFSCREEN_GUARD 1
static const uint64_t AUTOHDR_OFFSCREEN_SEQ_BIT = (1ull << 63);
static const void *const k_ah_ane_q_key = &k_ah_ane_q_key;
static const void *const k_ah_ane_load_q_key = &k_ah_ane_load_q_key;
static inline void autohdr_neural_offscreen_begin(void) {
    atomic_fetch_add_explicit(&g_ah_offscreen_inflight, 1, memory_order_acq_rel);
}
static inline void autohdr_neural_offscreen_end(void) {
    uint64_t cur = atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire);
    while (cur > 0 && !atomic_compare_exchange_weak_explicit(&g_ah_offscreen_inflight, &cur, cur - 1,
                                                             memory_order_acq_rel, memory_order_acquire)) {}
}

// Thermal / power step-aside cache (polled max once per second)
static _Atomic uint64_t g_ah_power_at;
static _Atomic int g_ah_th;
static _Atomic int g_ah_lp;
static _Atomic int g_ah_battery;
static _Atomic int g_ah_stepped_aside;
static _Atomic int g_ah_ramp_rem;
static inline float autohdr_transition_headroom(float hr) {
    int rem = atomic_load_explicit(&g_ah_ramp_rem, memory_order_relaxed);
    if (rem <= 0 || hr <= 1.0f) return hr;
    int prev = atomic_fetch_sub_explicit(&g_ah_ramp_rem, 1, memory_order_relaxed);
    if (prev <= 0) { atomic_store_explicit(&g_ah_ramp_rem, 0, memory_order_relaxed); return hr; }
    float frac = (float)(9 - (prev > 8 ? 8 : prev)) / 8.0f;
    float eased = 0.35f + 0.65f * frac;
    return 1.0f + (hr - 1.0f) * eased;
}

// Telemetry counters (for logging and unit tests)
static _Atomic uint64_t g_ah_mpp_dispatches;
static _Atomic uint64_t g_ah_ml_dispatches;
static _Atomic uint64_t g_ah_reuse_hits;
static _Atomic uint64_t g_ah_dark_skips;
static _Atomic uint64_t g_ah_probe_dispatches;
static _Atomic uint64_t g_ah_power_skips;
static _Atomic uint64_t g_ah_cpu_stat_clears;
static _Atomic uint64_t g_ah_ane_hits;
static _Atomic uint64_t g_ah_ane_fallbacks;
static _Atomic uint64_t g_ah_ane_zc_hits;
static _Alignas(128) union { _Atomic uint64_t v; char pad[128]; } g_ah_cadence_skips_line_;
#define g_ah_cadence_skips (g_ah_cadence_skips_line_.v)

// Wave 59 dynamic steady-scene cadence state (guarded by g_ah_lk)
static uint32_t g_ah_steady_streak;
static uint32_t g_ah_cadence_phase;
static uint64_t g_ah_cad_last_stat_seq;
static uint32_t g_ah_cad_prev_luma_q10;
static uint32_t g_ah_cad_prev_hi_q10;
static uint32_t g_ah_cad_prev_sum_hi_q10;
static int      g_ah_cad_has_stat;
static NSUInteger g_ah_cad_prev_r[4];

// Wave 50 (DM_AUTOHDR_ANE): async t-1 dedicated Apple Neural Engine execution state
static _Atomic int g_ah_ane_state;   // 0 uninit, 1 loading, 2 ready, -1 disabled/failed
static int g_ah_ane_loaded_once;     // 1 once .mlmodelc is compiled & cached on disk
static nvn_ane_model_t *g_ah_ane_model;
static dispatch_queue_t g_ah_ane_q;
static dispatch_queue_t g_ah_ane_load_q;
static dispatch_queue_t g_ah_ane_cur_load_q;
static id<MTLBuffer> g_ah_ane_in[2];
static id<MTLBuffer> g_ah_ane_out[2];
static uint64_t g_ah_ane_seq[2];
static _Atomic int g_ah_ane_busy[2];
static _Atomic int g_ah_ane_ready_slot = -1;
static _Atomic uint64_t g_ah_ane_ready_seq;
static _Atomic uint64_t g_ah_ane_gen;
static int g_ah_ane_next_slot;
static uint64_t g_ah_ane_cut_seq;
static uint64_t g_ah_ane_consumed_seq;
static uint64_t g_ah_ane_last_stat_seq;
static uint32_t g_ah_ane_prev_luma_q10;
static uint32_t g_ah_ane_prev_hi_q10;
static int g_ah_ane_has_luma;

// Wave B1: bounded cool-device ANE miss hold & analytical crossfade (guarded by g_ah_lk; published weight DM_LINE-isolated)
static uint64_t g_ah_last_valid_ns;
static uint64_t g_ah_last_valid_seq;
static NSUInteger g_ah_last_valid_w;
static NSUInteger g_ah_last_valid_h;
static NSUInteger g_ah_last_valid_r[4];
static uint32_t g_ah_hold_miss_frames;
static int g_ah_hold_expired_latch;
static uint32_t g_ah_hold_recover_rem;
DM_LINE(_Atomic uint32_t, g_ah_hold_weight_bits, 0x3f800000u);   // 1.0f IEEE-754
#define g_ah_hold_weight_bits (g_ah_hold_weight_bits_line_.g_ah_hold_weight_bits)
DM_LINE(_Atomic uint64_t, g_ah_hold_hits);
#define g_ah_hold_hits (g_ah_hold_hits_line_.g_ah_hold_hits)
DM_LINE(_Atomic uint64_t, g_ah_hold_expired);
#define g_ah_hold_expired (g_ah_hold_expired_line_.g_ah_hold_expired)
DM_LINE(_Atomic uint64_t, g_ah_hold_cut_inval);
#define g_ah_hold_cut_inval (g_ah_hold_cut_inval_line_.g_ah_hold_cut_inval)

static inline void autohdr_hold_set_weight(float w) {
    uint32_t bits = 0u;
    memcpy(&bits, &w, sizeof bits);
    atomic_store_explicit(&g_ah_hold_weight_bits, bits, memory_order_relaxed);
}
static inline float autohdr_hold_get_weight(void) {
    uint32_t bits = atomic_load_explicit(&g_ah_hold_weight_bits, memory_order_relaxed);
    float w = 1.0f;
    memcpy(&w, &bits, sizeof w);
    return w;
}
static inline float autohdr_neural_encode_edr_param(float hr) {
    if (hr <= 0.0f) return hr;
    float w = autohdr_hold_get_weight();
    if (w > 0.0f && w < 0.9995f) {
        float q = floorf(fminf(fmaxf(w, 1.0f / 4096.0f), 4095.0f / 4096.0f) * 4096.0f + 0.5f);
        return 16.0f * q + fminf(hr, 8.0f);
    }
    return hr;
}
static inline float autohdr_neural_encode_edr_param_for(float hr, int live) {
    return live ? autohdr_neural_encode_edr_param(hr) : hr;
}
static inline void autohdr_hold_reset_locked(void) {
    g_ah_last_valid_ns = 0;
    g_ah_last_valid_seq = 0;
    g_ah_last_valid_w = 0;
    g_ah_last_valid_h = 0;
    memset(g_ah_last_valid_r, 0, sizeof g_ah_last_valid_r);
    g_ah_hold_miss_frames = 0;
    g_ah_hold_expired_latch = 0;
    g_ah_hold_recover_rem = 0;
    autohdr_hold_set_weight(1.0f);
}
static inline int autohdr_hold_geom_changed_locked(NSUInteger src_w, NSUInteger src_h, const NSUInteger r[4]) {
    if (!g_ah_last_valid_w || !g_ah_last_valid_h || !g_ah_last_valid_r[2] || !g_ah_last_valid_r[3]) return 1;
    if (src_w != g_ah_last_valid_w || src_h != g_ah_last_valid_h) return 1;
    double ar_diff = fabs(((double)r[2] * (double)g_ah_last_valid_r[3]) /
                          ((double)r[3] * (double)g_ah_last_valid_r[2]) - 1.0);
    if (ar_diff >= 0.01) return 1;
    double dw = fabs((double)r[2] - (double)g_ah_last_valid_r[2]) / (double)g_ah_last_valid_r[2];
    double dh = fabs((double)r[3] - (double)g_ah_last_valid_r[3]) / (double)g_ah_last_valid_r[3];
    return dw > 0.10 || dh > 0.10;
}

static int autohdr_ane_preferred(void) {
    char e[16] = "";
    if (front_env_copy("DM_AUTOHDR_ANE", e, sizeof e) && *e) return atoi(e) != 0;
    return (TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST) ? 1 : ((dm_gov_rail_flags() & NX_GOV_RAIL_PREFER_ANE) != 0u ? 1 : 0);
}

static void autohdr_ane_init_locked(void) {
    if (atomic_load_explicit(&g_ah_native_hdr_active, memory_order_acquire) != 0) return;
    if (atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) != 0) return;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc || !nvn_ane_eval_f16 || !nvn_ane_available()) {
        atomic_store_explicit(&g_ah_ane_state, -1, memory_order_release);
        return;
    }
    if (!g_ah_pso_ml_pack || !g_ah_pso_ml_apply) {
        NSError *e = nil;
        id<MTLLibrary> lib = host_lib("present", &e);
        id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
        id<MTLComputePipelineState> p_pack = comp ? host_msl_cps_simd(comp, lib, @"autohdr_ml_pack", nil, &e) : nil;
        id<MTLComputePipelineState> p_apply = p_pack ? host_msl_cps_simd(comp, lib, @"autohdr_ml_apply", nil, &e) : nil;
        if (!p_pack || !p_apply) {
            atomic_store_explicit(&g_ah_ane_state, -1, memory_order_release);
            return;
        }
        g_ah_pso_ml_pack = p_pack;
        g_ah_pso_ml_apply = p_apply;
    }
    int z = 0;
    if (!atomic_compare_exchange_strong(&g_ah_ane_state, &z, 1)) return;
    if (!g_ah_ane_q) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_ah_ane_q = dispatch_queue_create("nx18.autohdr.ane.eval", attr);
        dispatch_queue_set_specific(g_ah_ane_q, k_ah_ane_q_key, (void *)k_ah_ane_q_key, NULL);
    }
    if (!g_ah_ane_load_q) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_ah_ane_load_q = dispatch_queue_create("nx18.autohdr.ane.load", attr);
        dispatch_queue_set_specific(g_ah_ane_load_q, k_ah_ane_load_q_key, (void *)k_ah_ane_load_q_key, NULL);
    }
    // Cold first-time .mlmodelc compile stays on UTILITY (E-cores); cached reloads after background
    // trim only mmap the on-disk bundle (~6 ms) and run on USER_INITIATED so resume stays snappy.
    dispatch_queue_t load_q = g_ah_ane_loaded_once ? g_ah_ane_q : g_ah_ane_load_q;
    g_ah_ane_cur_load_q = load_q;
    dispatch_async(load_q, ^{ @autoreleasepool {
        if (atomic_load_explicit(&g_ah_native_hdr_active, memory_order_acquire) != 0) {
            atomic_store_explicit(&g_ah_ane_state, 0, memory_order_release);
            return;
        }
        uint64_t t0 = now_ns();
        nvn_ane_model_t *m = nvn_ane_load_mlmodelc("autohdr", AUTOHDR_ANE_PKG_HASH, k_autohdr_ane_files, AUTOHDR_ANE_PKG_FILE_COUNT);
        if (!m) {
            atomic_store_explicit(&g_ah_ane_state, -1, memory_order_release);
            MLOG("present: neural Auto-HDR ANE model load failed; keeping inline GPU MPP");
            return;
        }
        os_unfair_lock_lock(&g_ah_lk);
        if (atomic_load_explicit(&g_ah_native_hdr_active, memory_order_acquire) != 0) {
            g_ah_ane_loaded_once = 1;
            atomic_store_explicit(&g_ah_ane_state, 0, memory_order_release);
            os_unfair_lock_unlock(&g_ah_lk);
            if (nvn_ane_free) nvn_ane_free(m);
            return;
        }
        g_ah_ane_model = m;
        g_ah_ane_loaded_once = 1;
        atomic_store_explicit(&g_ah_ane_state, 2, memory_order_release);
        os_unfair_lock_unlock(&g_ah_lk);
        MLOG("present: neural Auto-HDR AutoHdrGainNet (w6_pal, [1,6,135,240]->[1,2,135,240]) ready on dedicated ANE (%.1f ms)", (now_ns() - t0) / 1e6);
    } });
}

static int autohdr_ane_ensure_res_locked(void) {
    if (g_ah_ane_in[0] && g_ah_ane_out[0] && g_ah_ane_in[1] && g_ah_ane_out[1]) return 1;
    const size_t in_b = (size_t)6 * AUTOHDR_GRID_H * AH_ANE_STRIDE * 2u;
    const size_t out_len = (size_t)2 * AUTOHDR_GRID_H * AH_ANE_STRIDE * 2u;
    const NSUInteger out_b = ((NSUInteger)out_len + 63u) & ~(NSUInteger)63u;
    for (int s = 0; s < 2; s++) {
        if (!g_ah_ane_in[s]) {
            g_ah_ane_in[s] = [g_dev newBufferWithLength:in_b options:MTLResourceStorageModeShared];
            if (!g_ah_ane_in[s]) return 0;
            g_ah_ane_in[s].label = s == 0 ? @"autohdr ane in 0" : @"autohdr ane in 1";
            res_add(g_ah_ane_in[s]);
        }
        if (!g_ah_ane_out[s]) {
            g_ah_ane_out[s] = [g_dev newBufferWithLength:out_b options:MTLResourceStorageModeShared];
            if (!g_ah_ane_out[s]) return 0;
            g_ah_ane_out[s].label = s == 0 ? @"autohdr ane out 0" : @"autohdr ane out 1";
            res_add(g_ah_ane_out[s]);
        }
    }
    res_commit();
    return 1;
}

static int autohdr_neural_wanted(void) {
    char e[32] = "";
    if (!front_env_copy("DM_AUTO_HDR", e, sizeof e) || !*e) return 0;
    if (!strcmp(e, "2") || !strcasecmp(e, "neural")) return 1;
    return 0;
}

static int autohdr_mpp_preferred(void) {
    char e[16] = "";
    if (front_env_copy("DM_AUTOHDR_MPP", e, sizeof e) && *e && !strcmp(e, "0")) return 0;
    return 1;
}

static int autohdr_power_step_aside(void) {
    uint64_t t = now_ns();
    uint64_t at = atomic_load_explicit(&g_ah_power_at, memory_order_relaxed);
    if (!at || t < at || (t - at) >= 1000000000ull) {
        atomic_store_explicit(&g_ah_power_at, t, memory_order_relaxed);
        int th = nx_thermal_level_now();
        int lp = dm_low_power_now();
        if (th < 0) {
            NSProcessInfo *pi = NSProcessInfo.processInfo;
            th = (int)pi.thermalState;
            lp = lp || pi.lowPowerModeEnabled;
        }
        atomic_store_explicit(&g_ah_th, th, memory_order_relaxed);
        atomic_store_explicit(&g_ah_lp, lp, memory_order_relaxed);
        char p[32] = "";
        int bat = front_env_copy("DM_PRESET", p, sizeof p) && !strcasecmp(p, "battery");
        atomic_store_explicit(&g_ah_battery, bat, memory_order_relaxed);
    }
    int th = atomic_load_explicit(&g_ah_th, memory_order_relaxed);
    int lp = atomic_load_explicit(&g_ah_lp, memory_order_relaxed);
    int bat = atomic_load_explicit(&g_ah_battery, memory_order_relaxed);
    int rung = nvn_heat_rung();
    // Thermal-smart Fair (1) ANE preference: keep < 0.2 W ANE Auto-HDR active at rung == 1,
    // stepping aside only at th >= 2 / rung >= 2 (or on GPU MPP/ML mode at rung > 0).
    int ane_ready = autohdr_ane_preferred() && atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) == 2;
    dm_gov_note_autohdr_ane(ane_ready);
    int rung_aside = ane_ready ? (rung >= 2) : (rung > 0);
    int gov_aside = ((dm_gov_rail_flags() & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u) ||
                    !dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR);
    int aside = (th >= 2 || rung_aside || lp != 0 || bat != 0 || gov_aside);
    int prev = atomic_exchange_explicit(&g_ah_stepped_aside, aside, memory_order_relaxed);
    if (aside != prev) {
        atomic_store_explicit(&g_ah_ramp_rem, 8, memory_order_relaxed);
        MLOG("present: neural Auto-HDR %s (thermal=%d, heat_rung=%d, low_power=%d, battery=%d, gov=%d)",
             aside ? "steps aside -> fs_edr fallback" : "resumed", th, rung, lp, bat, gov_aside);
    }
    return aside;
}

static int autohdr_base_init_locked(void) {
    if (g_ah_base_state) return g_ah_base_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_lib("present", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> p_down = comp ? host_msl_cps_simd(comp, lib, @"autohdr_downsample", nil, &e) : nil;
    id<MTLComputePipelineState> p_coarse = p_down ? host_msl_cps_simd(comp, lib, @"autohdr_coarse", nil, &e) : nil;
    id<MTLComputePipelineState> p_smooth = p_coarse ? host_msl_cps_simd(comp, lib, @"autohdr_gain_smooth", nil, &e) : nil;
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp = p_smooth ? [g_dev newSamplerStateWithDescriptor:sd] : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5;
    ad.maxSamplerStateBindCount = 1;
    ad.maxBufferBindCount = 4;
    ad.initializeBindings = YES;
    id<MTL4ArgumentTable> ats[AUTOHDR_TOTAL_SLOTS] = {nil};
    int ats_ok = (samp != nil);
    for (int i = 0; ats_ok && i < AUTOHDR_TOTAL_SLOTS; i++) {
        ats[i] = [g_dev newArgumentTableWithDescriptor:ad error:&e];
        if (!ats[i]) ats_ok = 0;
    }
    if (!p_down || !p_coarse || !p_smooth || !samp || !ats_ok ||
        p_down.maxTotalThreadsPerThreadgroup < 256 ||
        p_coarse.maxTotalThreadsPerThreadgroup < 256 ||
        p_smooth.maxTotalThreadsPerThreadgroup < 256) {
        g_ah_base_state = 2;
        MLOG("present: neural Auto-HDR base compute init failed (%s)", e ? e.localizedDescription.UTF8String : "no error");
        return 0;
    }
    g_ah_pso_down = p_down;
    g_ah_pso_coarse = p_coarse;
    g_ah_pso_smooth = p_smooth;
    g_ah_samp = samp;
    for (int i = 0; i < AUTOHDR_TOTAL_SLOTS; i++) g_ah_at[i] = ats[i];
    g_ah_base_state = 1;
    return 1;
}

// Lazy fallback for standalone autohdr_coarse_box: fused autohdr_downsample writes g_ah_box directly when fuse_box is set,
// so skip compiling g_ah_pso_box during startup unless the unfused fallback path is ever entered.
static id<MTLComputePipelineState> autohdr_box_pso_locked(void) {
    if (g_ah_pso_box) return g_ah_pso_box;
    if (!g_dev) return nil;
    NSError *e = nil;
    id<MTLLibrary> lib = host_lib("present", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> p_box = comp ? host_msl_cps_simd(comp, lib, @"autohdr_coarse_box", nil, &e) : nil;
    if (p_box && p_box.maxTotalThreadsPerThreadgroup >= 256) g_ah_pso_box = p_box;
    return g_ah_pso_box;
}

static int autohdr_mpp_init_locked(void) {
    if (g_ah_mpp_state) return g_ah_mpp_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_lib("present", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> pso = comp ? host_msl_cps_simd(comp, lib, @"autohdr_mpp_gain", nil, &e) : nil;
    if (!pso || pso.maxTotalThreadsPerThreadgroup < 128) {
        g_ah_mpp_state = 2;
        MLOG("present: neural Auto-HDR inline MPP unavailable (%s); falling back to Core AI .mtlpackage",
             e ? e.localizedDescription.UTF8String : "kernel missing");
        return 0;
    }
    NSUInteger wbytes = sizeof(k_autohdr_mpp_weights_fp16);
    id<MTLBuffer> wbuf = [g_dev newBufferWithBytes:k_autohdr_mpp_weights_fp16
                                            length:wbytes
                                           options:MTLResourceStorageModeShared];
    if (!wbuf) {
        g_ah_mpp_state = 2;
        return 0;
    }
    wbuf.label = @"autohdr mpp weights";
    res_add(wbuf);
    res_commit();
    g_ah_pso_mpp = pso;
    g_ah_mpp_wbuf = wbuf;
    g_ah_mpp_state = 1;
    MLOG("present: neural Auto-HDR inline Metal 4.1 MPPTensorOpsConvolution2d initialized (%u FP16 weights, %lu B)",
         AUTOHDR_MPP_WEIGHT_HALFS, (unsigned long)wbytes);
    return 1;
}

static int autohdr_ml_init_locked(void) {
    if (g_ah_ml_state) return g_ah_ml_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:@("nx18_autohdr_coreai_" AUTOHDR_COREAI_PKG_HASH ".mtlpackage")];
    NSString *manifest = [dst stringByAppendingPathComponent:@"manifest.json"];
    BOOL dst_ok = [fm fileExistsAtPath:dst];
    if (dst_ok) {
        for (unsigned i = 0; i < AUTOHDR_COREAI_PKG_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_autohdr_coreai_files[i].rel_path];
            NSString *full = [dst stringByAppendingPathComponent:rel];
            BOOL is_dir = NO;
            NSDictionary *attrs = [fm fileExistsAtPath:full isDirectory:&is_dir] && !is_dir
                ? [fm attributesOfItemAtPath:full error:nil] : nil;
            if (!attrs || [attrs fileSize] != (unsigned long long)k_autohdr_coreai_files[i].len) {
                dst_ok = NO;
                break;
            }
        }
    }
    if (!dst_ok) {
        [fm removeItemAtPath:dst error:nil];
        NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d.%llu", dst, (int)getpid(), (unsigned long long)now_ns()];
        BOOL ok = [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:&e];
        for (unsigned i = 0; ok && i < AUTOHDR_COREAI_PKG_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_autohdr_coreai_files[i].rel_path];
            NSString *full = [tmp stringByAppendingPathComponent:rel];
            NSString *parent = [full stringByDeletingLastPathComponent];
            ok = [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&e];
            if (ok) {
                NSData *d = [NSData dataWithBytesNoCopy:(void *)k_autohdr_coreai_files[i].data
                                                 length:k_autohdr_coreai_files[i].len
                                           freeWhenDone:NO];
                ok = [d writeToFile:full options:0 error:&e];
            }
        }
        if (ok) {
            if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
                [fm removeItemAtPath:tmp error:nil];
                ok = [fm fileExistsAtPath:manifest];
            }
        } else {
            [fm removeItemAtPath:tmp error:nil];
        }
        if (!ok) {
            g_ah_ml_state = 2;
            MLOG("present: neural Auto-HDR Core AI .mtlpackage unpack failed (%s)",
                 e ? e.localizedDescription.UTF8String : "io error");
            return 0;
        }
    }
    id<MTLLibrary> mllib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:dst isDirectory:YES] error:&e];
    id<MTLLibrary> lib = mllib ? host_lib("present", &e) : nil;
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> p_pack = comp ? host_msl_cps_simd(comp, lib, @"autohdr_ml_pack", nil, &e) : nil;
    id<MTLComputePipelineState> p_apply = p_pack ? host_msl_cps_simd(comp, lib, @"autohdr_ml_apply", nil, &e) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 2;
    ad.initializeBindings = YES;
    id<MTL4ArgumentTable> mlats[AUTOHDR_TOTAL_SLOTS] = {nil};
    int mlats_ok = (p_apply != nil);
    for (int i = 0; mlats_ok && i < AUTOHDR_TOTAL_SLOTS; i++) {
        mlats[i] = [g_dev newArgumentTableWithDescriptor:ad error:&e];
        if (!mlats[i]) mlats_ok = 0;
    }
    if (!mllib || !p_pack || !p_apply || !mlats_ok || p_pack.maxTotalThreadsPerThreadgroup < 256 || p_apply.maxTotalThreadsPerThreadgroup < 256) {
        g_ah_ml_state = 2;
        MLOG("present: neural Auto-HDR Core AI ML pipeline unavailable (%s)",
             e ? e.localizedDescription.UTF8String : "no error");
        return 0;
    }
    g_ah_ml_lib = mllib;
    g_ah_pso_ml_pack = p_pack;
    g_ah_pso_ml_apply = p_apply;
    for (int i = 0; i < AUTOHDR_TOTAL_SLOTS; i++) g_ah_ml_at[i] = mlats[i];
    g_ah_ml_state = 1;
    MLOG("present: neural Auto-HDR Core AI .mtlpackage initialized (pkg %s, %s, %u B)",
         AUTOHDR_COREAI_PKG_HASH, AUTOHDR_COREAI_COMPRESSION, AUTOHDR_COREAI_PKG_TOTAL_BYTES);
    return 1;
}

static int autohdr_make_tensor_locked(NSUInteger gw, NSUInteger gh, NSUInteger stride, NSUInteger ch,
                                      __strong id<MTLBuffer> *buf_out, __strong id<MTLTensor> *ten_out,
                                      NSString *label) {
    MTLTensorDescriptor *td = [MTLTensorDescriptor new];
    td.dataType = MTLTensorDataTypeFloat16;
    td.usage = MTLTensorUsageMachineLearning | MTLTensorUsageCompute;
    td.storageMode = MTLStorageModePrivate;
    NSInteger dims[4] = {(NSInteger)gw, (NSInteger)gh, (NSInteger)ch, 1};
    NSInteger strides[4] = {1, (NSInteger)stride, (NSInteger)(stride * gh), (NSInteger)(stride * gh * ch)};
    td.dimensions = [[MTLTensorExtents alloc] initWithRank:4 values:dims];
    td.strides = [[MTLTensorExtents alloc] initWithRank:4 values:strides];
    MTLSizeAndAlign sa = [g_dev tensorSizeAndAlignWithDescriptor:td];
    NSUInteger sz = sa.size < 4096ul ? 4096ul : sa.size;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:sz options:MTLResourceStorageModePrivate];
    if (!buf) return 0;
    buf.label = label;
    NSError *e = nil;
    id<MTLTensor> ten = [buf newTensorWithDescriptor:td offset:0 error:&e];
    if (!ten) return 0;
    ten.label = label;
    res_add(buf);
    res_add(ten);
    *buf_out = buf;
    *ten_out = ten;
    return 1;
}

static int autohdr_ensure_res_locked(int live, int use_ml, int slot) {
    int added = 0;
    NSUInteger gw = AUTOHDR_GRID_W, gh = AUTOHDR_GRID_H;
    if (!g_ah_feat0) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:gw
                                                                                     height:gh
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        g_ah_feat0 = [g_dev newTextureWithDescriptor:td];
        if (!g_ah_feat0) return 0;
        g_ah_feat0.label = @"autohdr feat0";
        res_add(g_ah_feat0);
        added = 1;
    }
    if (!g_ah_box) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:AUTOHDR_COARSE_W
                                                                                     height:AUTOHDR_COARSE_H
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        g_ah_box = [g_dev newTextureWithDescriptor:td];
        if (!g_ah_box) return 0;
        g_ah_box.label = @"autohdr coarse box";
        res_add(g_ah_box);
        added = 1;
    }
    if (!g_ah_coarse) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:AUTOHDR_COARSE_W
                                                                                     height:AUTOHDR_COARSE_H
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        g_ah_coarse = [g_dev newTextureWithDescriptor:td];
        if (!g_ah_coarse) return 0;
        g_ah_coarse.label = @"autohdr coarse ctx";
        res_add(g_ah_coarse);
        added = 1;
    }
    if (!g_ah_gain_raw) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                      width:gw
                                                                                     height:gh
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        g_ah_gain_raw = [g_dev newTextureWithDescriptor:td];
        if (!g_ah_gain_raw) return 0;
        g_ah_gain_raw.label = @"autohdr gain raw";
        res_add(g_ah_gain_raw);
        added = 1;
    }
    for (int i = 0; i < 2; i++) {
        if (!g_ah_gain[i]) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                          width:gw
                                                                                         height:gh
                                                                                      mipmapped:NO];
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            td.storageMode = MTLStorageModePrivate;
            g_ah_gain[i] = [g_dev newTextureWithDescriptor:td];
            if (!g_ah_gain[i]) return 0;
            g_ah_gain[i].label = i == 0 ? @"autohdr gain 0" : @"autohdr gain 1";
            res_add(g_ah_gain[i]);
            added = 1;
        }
    }
    if (!live && !g_ah_gain_off) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float
                                                                                      width:gw
                                                                                     height:gh
                                                                                  mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModePrivate;
        g_ah_gain_off = [g_dev newTextureWithDescriptor:td];
        if (!g_ah_gain_off) return 0;
        g_ah_gain_off.label = @"autohdr offscreen gain";
        res_add(g_ah_gain_off);
        added = 1;
    }
    if (!g_ah_stat_buf) {
        g_ah_stat_buf = [g_dev newBufferWithLength:(NSUInteger)(AUTOHDR_TOTAL_SLOTS * AUTOHDR_STAT_STRIDE)
                                           options:MTLResourceStorageModeShared];
        if (!g_ah_stat_buf) return 0;
        memset(g_ah_stat_buf.contents, 0, AUTOHDR_TOTAL_SLOTS * AUTOHDR_STAT_STRIDE);
        g_ah_stat_buf.label = @"autohdr stat";
        res_add(g_ah_stat_buf);
        added = 1;
    }
    if (!g_ah_param_buf) {
        g_ah_param_buf = [g_dev newBufferWithLength:(NSUInteger)(AUTOHDR_TOTAL_SLOTS * AUTOHDR_PARAM_STRIDE)
                                            options:MTLResourceStorageModeShared];
        if (!g_ah_param_buf) return 0;
        g_ah_param_buf.label = @"autohdr params";
        res_add(g_ah_param_buf);
        added = 1;
    }
    if (use_ml) {
        NSUInteger s = (gw + 63ul) & ~63ul;
        if (!g_ah_ml_pso) {
            MTL4LibraryFunctionDescriptor *fn = [MTL4LibraryFunctionDescriptor new];
            fn.library = g_ah_ml_lib;
            fn.name = @"main";
            MTL4MachineLearningPipelineDescriptor *md = [MTL4MachineLearningPipelineDescriptor new];
            md.machineLearningFunctionDescriptor = fn;
            NSInteger in_dims[4] = {(NSInteger)gw, (NSInteger)gh, 6, 1};
            [md setInputDimensions:[[MTLTensorExtents alloc] initWithRank:4 values:in_dims] atBufferIndex:0];
            NSError *e = nil;
            id<MTL4Compiler> comp = mtl_comp4();
            id<MTL4MachineLearningPipelineState> pso = comp ? [comp newMachineLearningPipelineStateWithDescriptor:md error:&e] : nil;
            if (!pso) {
                MLOG("present: neural Auto-HDR Core AI ML PSO build failed (%s)",
                     e ? e.localizedDescription.UTF8String : "no error");
                return 0;
            }
            g_ah_ml_pso = pso;
            g_ah_ml_stride = s;
        }
        if (!g_ah_ml_heap) {
            NSUInteger hsz = g_ah_ml_pso.intermediatesHeapSize;
            if (hsz < 16384ul) hsz = 16384ul;
            MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
            hd.type = MTLHeapTypePlacement;
            hd.storageMode = MTLStorageModePrivate;
            hd.size = hsz;
            id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
            if (!heap) return 0;
            heap.label = @"autohdr coreai heap";
            res_add(heap);
            g_ah_ml_heap = heap;
            g_ah_ml_stride = s;
            added = 1;
        }
        if (!g_ah_ml_in_ten[slot]) {
            if (!autohdr_make_tensor_locked(gw, gh, g_ah_ml_stride, 6, &g_ah_ml_in_buf[slot], &g_ah_ml_in_ten[slot], @"autohdr ml in")) return 0;
            added = 1;
        }
        if (!g_ah_ml_out_ten[slot]) {
            if (!autohdr_make_tensor_locked(gw, gh, g_ah_ml_stride, 2, &g_ah_ml_out_buf[slot], &g_ah_ml_out_ten[slot], @"autohdr ml out")) return 0;
            added = 1;
        }
    }
    if (added) res_commit();
    return 1;
}

static id<MTLTexture> autohdr_neural_reuse_tex(void) {
    if (!autohdr_neural_wanted() || autohdr_power_step_aside()) return nil;
    os_unfair_lock_lock(&g_ah_lk);
    uint64_t now_t = now_ns();
    int expired = g_ah_hold_expired_latch ||
                  (g_ah_hold_miss_frames > 0 && g_ah_last_valid_ns &&
                   now_t >= g_ah_last_valid_ns && (now_t - g_ah_last_valid_ns) > AUTOHDR_HOLD_MAX_NS);
    id<MTLTexture> tex = (g_ah_have_valid && !g_ah_in_dark_skip && !expired) ? g_ah_gain[g_ah_cur_ring] : nil;
    os_unfair_lock_unlock(&g_ah_lk);
    return tex;
}

static int autohdr_ane_eval_slot(nvn_ane_model_t *m, const void *in_f16, const uint32_t ish[4],
                                 void *out_f16, const uint32_t osh[4], size_t out_backing_bytes) {
    int was_zc = 0;
    int ok = 0;
    if (nvn_ane_eval_f16_strided) {
        ok = nvn_ane_eval_f16_strided(m, in_f16, ish, AH_ANE_STRIDE,
                                      out_f16, osh, AH_ANE_STRIDE, out_backing_bytes, &was_zc);
    } else {
        const int ish_i[4] = {(int)ish[0], (int)ish[1], (int)ish[2], (int)ish[3]};
        const int osh_i[4] = {(int)osh[0], (int)osh[1], (int)osh[2], (int)osh[3]};
        ok = nvn_ane_eval_f16_zero_copy
            ? nvn_ane_eval_f16_zero_copy(m, in_f16, ish_i, out_f16, osh_i, &was_zc)
            : (nvn_ane_eval_f16 ? nvn_ane_eval_f16(m, in_f16, ish_i, out_f16, osh_i) : 0);
    }
    if (ok && was_zc) {
        atomic_fetch_add_explicit(&g_ah_ane_zc_hits, 1, memory_order_relaxed);
    }
    return ok;
}

static void autohdr_neural_note_done(uint64_t slot_seq) {
    if (!slot_seq) return;
    if (slot_seq & AUTOHDR_OFFSCREEN_SEQ_BIT) {
        uint64_t prev = atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire);
        while (prev > 0 &&
               !atomic_compare_exchange_weak_explicit(&g_ah_offscreen_inflight, &prev, prev - 1,
                                                      memory_order_acq_rel, memory_order_acquire)) {
        }
        return;
    }
    uint64_t cur = atomic_load_explicit(&g_ah_done_seq, memory_order_relaxed);
    while (cur < slot_seq &&
           !atomic_compare_exchange_weak_explicit(&g_ah_done_seq, &cur, slot_seq,
                                                  memory_order_release, memory_order_relaxed)) {
    }
    int ane_st = atomic_load_explicit(&g_ah_ane_state, memory_order_acquire);
    if (ane_st != 1 && ane_st != 2 &&
        !atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire) &&
        !atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire)) {
        return;
    }
    id<MTLBuffer> in_b = nil, out_b = nil;
    int target_slot = -1;
    uint64_t eval_seq = 0;
    uint64_t gsnap = 0;
    nvn_ane_model_t *am = NULL;
    dispatch_queue_t eval_q = nil, load_q = nil;
    os_unfair_lock_lock(&g_ah_lk);
    ane_st = atomic_load_explicit(&g_ah_ane_state, memory_order_acquire);
    int pick = -1;
    for (int s = 0; s < 2; s++) {
        if (g_ah_ane_seq[s] && g_ah_ane_seq[s] == slot_seq) {
            pick = s;
            break;
        }
    }
    if (pick < 0) {
        for (int s = 0; s < 2; s++) {
            if (g_ah_ane_seq[s] && g_ah_ane_seq[s] < slot_seq) {
                if (pick < 0 || g_ah_ane_seq[s] < g_ah_ane_seq[pick]) pick = s;
            }
        }
    }
    if (pick >= 0) {
        target_slot = pick;
        eval_seq = g_ah_ane_seq[pick];
        g_ah_ane_seq[pick] = 0;
        in_b = g_ah_ane_in[pick];
        out_b = g_ah_ane_out[pick];
        gsnap = atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire);
        am = g_ah_ane_model;
        eval_q = g_ah_ane_q;
        load_q = g_ah_ane_cur_load_q;
    }
    os_unfair_lock_unlock(&g_ah_lk);
    if (target_slot >= 0) {
        if (!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR)) {
            atomic_store_explicit(&g_ah_ane_busy[target_slot], 0, memory_order_release);
        } else if (ane_st == 2 && in_b && out_b && am && eval_q) {
            dispatch_async(eval_q, ^{ @autoreleasepool {
                const uint32_t ish[4] = {1u, 6u, AUTOHDR_GRID_H, AUTOHDR_GRID_W};
                const uint32_t osh[4] = {1u, 2u, AUTOHDR_GRID_H, AUTOHDR_GRID_W};
                if (dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR) &&
                    atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire) == gsnap) {
                    dm_gov_note_ah_ane(1u);
                    if (autohdr_ane_eval_slot(am, in_b.contents, ish, out_b.contents, osh, out_b.length)) {
                        if (atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire) == gsnap) {
                            atomic_store_explicit(&g_ah_ane_ready_seq, eval_seq, memory_order_relaxed);
                            atomic_store_explicit(&g_ah_ane_ready_slot, target_slot, memory_order_release);
                        }
                    }
                    dm_gov_note_ah_ane(0u);
                }
                atomic_store_explicit(&g_ah_ane_busy[target_slot], 0, memory_order_release);
            } });
        } else if (ane_st == 1 && in_b && out_b && load_q && eval_q) {
            dispatch_async(load_q, ^{ @autoreleasepool {
                nvn_ane_model_t *am_loaded = NULL;
                os_unfair_lock_lock(&g_ah_lk);
                if (dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR) &&
                    atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire) == gsnap &&
                    atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) == 2 &&
                    g_ah_ane_model) {
                    am_loaded = g_ah_ane_model;
                }
                os_unfair_lock_unlock(&g_ah_lk);
                if (am_loaded) {
                    dispatch_async(eval_q, ^{ @autoreleasepool {
                        const uint32_t ish[4] = {1u, 6u, AUTOHDR_GRID_H, AUTOHDR_GRID_W};
                        const uint32_t osh[4] = {1u, 2u, AUTOHDR_GRID_H, AUTOHDR_GRID_W};
                        if (dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR) &&
                            atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire) == gsnap) {
                            dm_gov_note_ah_ane(1u);
                            if (autohdr_ane_eval_slot(am_loaded, in_b.contents, ish, out_b.contents, osh, out_b.length)) {
                                if (atomic_load_explicit(&g_ah_ane_gen, memory_order_acquire) == gsnap) {
                                    atomic_store_explicit(&g_ah_ane_ready_seq, eval_seq, memory_order_relaxed);
                                    atomic_store_explicit(&g_ah_ane_ready_slot, target_slot, memory_order_release);
                                }
                            }
                            dm_gov_note_ah_ane(0u);
                        }
                        atomic_store_explicit(&g_ah_ane_busy[target_slot], 0, memory_order_release);
                    } });
                } else {
                    atomic_store_explicit(&g_ah_ane_busy[target_slot], 0, memory_order_release);
                }
            } });
        } else {
            atomic_store_explicit(&g_ah_ane_busy[target_slot], 0, memory_order_release);
        }
    }
}

static MTLResourceID autohdr_srgb_src_rid_locked(id<MTLTexture> src_tex, MTLResourceID fallback_rid,
                                                 int live, uint64_t done_seq, uint64_t cur_seq, int *out_is_linear) {
    *out_is_linear = 0;
    if (!src_tex) return fallback_rid;
    MTLPixelFormat pf = src_tex.pixelFormat;
    if (pf == MTLPixelFormatRGBA8Unorm_sRGB || pf == MTLPixelFormatBGRA8Unorm_sRGB) {
        *out_is_linear = 1;
        return src_tex.gpuResourceID;
    }
    if (pf != MTLPixelFormatRGBA8Unorm && pf != MTLPixelFormatBGRA8Unorm) {
        return fallback_rid;
    }
    id<MTLTexture> parent = src_tex.parentTexture;
    if (parent &&
        (parent.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB || parent.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB) &&
        src_tex.parentRelativeLevel == 0 && src_tex.parentRelativeSlice == 0 &&
        parent.width == src_tex.width && parent.height == src_tex.height) {
        *out_is_linear = 1;
        return parent.gpuResourceID;
    }
    if (!live || !(src_tex.usage & MTLTextureUsagePixelFormatView)) {
        return fallback_rid;
    }
    MTLPixelFormat srgb_pf = (pf == MTLPixelFormatRGBA8Unorm)
        ? MTLPixelFormatRGBA8Unorm_sRGB
        : MTLPixelFormatBGRA8Unorm_sRGB;
    int free_slot = -1;
    for (int i = 0; i < AUTOHDR_SRGB_CACHE; i++) {
        id<MTLTexture> cached_src = g_ah_srgb_src[i];
        if (cached_src == src_tex && g_ah_srgb_view[i] && g_ah_srgb_view[i].pixelFormat == srgb_pf) {
            g_ah_srgb_seq[i] = cur_seq;
            *out_is_linear = 1;
            return g_ah_srgb_view[i].gpuResourceID;
        }
        if (free_slot < 0 && (!g_ah_srgb_view[i] || (cached_src == nil && g_ah_srgb_seq[i] <= done_seq))) {
            free_slot = i;
        }
    }
    if (free_slot < 0) {
        for (int k = 0; k < AUTOHDR_SRGB_CACHE; k++) {
            int i = (g_ah_srgb_rr + k) % AUTOHDR_SRGB_CACHE;
            if (g_ah_srgb_seq[i] <= done_seq) {
                free_slot = i;
                g_ah_srgb_rr = (i + 1) % AUTOHDR_SRGB_CACHE;
                break;
            }
        }
    }
    if (free_slot < 0) return fallback_rid;
    id<MTLTexture> v = [src_tex newTextureViewWithPixelFormat:srgb_pf];
    if (!v) return fallback_rid;
    if (g_ah_srgb_view[free_slot]) {
        res_remove(g_ah_srgb_view[free_slot]);
        g_ah_srgb_view[free_slot] = nil;
    }
    res_add(v);
    res_commit();
    g_ah_srgb_src[free_slot] = src_tex;
    g_ah_srgb_view[free_slot] = v;
    g_ah_srgb_seq[free_slot] = cur_seq;
    *out_is_linear = 1;
    return v.gpuResourceID;
}

static id<MTLTexture> autohdr_neural_encode_tex(id<MTL4CommandBuffer> cb, id<MTLTexture> src_tex,
                                                MTLResourceID src_rid,
                                                NSUInteger src_w, NSUInteger src_h,
                                                const NSUInteger r[4], int live, int reuse_only,
                                                uint64_t *out_slot_seq) {
    if (out_slot_seq) *out_slot_seq = 0;
    if (atomic_load_explicit(&g_ah_native_hdr_active, memory_order_acquire) != 0) return nil;
    if (!autohdr_neural_wanted() || !g_dev) return nil;
    if (autohdr_power_step_aside()) {
        atomic_fetch_add_explicit(&g_ah_power_skips, 1, memory_order_relaxed);
        os_unfair_lock_lock(&g_ah_lk);
        g_ah_have_valid = 0;
        g_ah_force_cut = 1;
        g_ah_steady_streak = 0u;
        g_ah_cadence_phase = 0u;
        g_ah_cad_has_stat = 0;
        autohdr_hold_reset_locked();
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }
    if (reuse_only) {
        id<MTLTexture> reuse = autohdr_neural_reuse_tex();
        if (reuse) atomic_fetch_add_explicit(&g_ah_reuse_hits, 1, memory_order_relaxed);
        return reuse;
    }
    if (!cb || !src_rid._impl || !src_w || !src_h || !r || r[2] == 0 || r[3] == 0) return nil;

    int want_mpp = autohdr_mpp_preferred();
    int want_ane = live && want_mpp && autohdr_ane_preferred();
    os_unfair_lock_lock(&g_ah_lk);
    if (!autohdr_base_init_locked()) {
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }
    if (want_ane) autohdr_ane_init_locked();
    int ane_st_pre = want_ane ? atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) : -1;
    int ane_ready_now = want_ane && (ane_st_pre == 2);
    int use_mpp = 0, use_ml = 0;
    if (want_mpp) {
        if (ane_ready_now) {
            // Dedicated AutoHdrAneNet is active & ready: defer GPU MPP PSO + weight buffer allocation until a GPU fallback frame actually needs it.
            use_mpp = 1;
        } else if (autohdr_mpp_init_locked()) {
            use_mpp = 1;
        } else if (autohdr_ml_init_locked()) {
            use_ml = 1;
        } else {
            os_unfair_lock_unlock(&g_ah_lk);
            return nil;
        }
    } else if (autohdr_ml_init_locked()) {
        use_ml = 1;
    } else if (autohdr_mpp_init_locked()) {
        use_mpp = 1;
    } else {
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }

    uint64_t done_seq = atomic_load_explicit(&g_ah_done_seq, memory_order_acquire);

    // Dark-scene early skip for live presents: inspect ONLY the most recent GPU-completed live AutoHdrStat slot
    int probe_only = 0;
    if (live && g_ah_live_frames > 0 && g_ah_stat_buf) {
        int done_slot = -1;
        uint64_t best_seq = 0;
        for (int s = 0; s < AUTOHDR_SLOTS; s++) {
            uint64_t sseq = g_ah_slot_seq[s];
            if (sseq > 0 && sseq <= done_seq && sseq > best_seq) {
                best_seq = sseq;
                done_slot = s;
            }
        }
        if (done_slot >= 0) {
            const autohdr_stat_t *last_st = (const autohdr_stat_t *)((const uint8_t *)g_ah_stat_buf.contents + (size_t)done_slot * AUTOHDR_STAT_STRIDE);
            uint32_t tot = last_st->total_cnt;
            uint32_t hi = last_st->hi_pixels;
            uint32_t mg = last_st->max_gain_q10;
            if (!g_ah_in_dark_skip) {
                if (tot > 0u && hi == 0u && mg > 0u && mg <= AUTOHDR_DARK_MAX_GAIN_Q10) {
                    g_ah_in_dark_skip = 1;
                    g_ah_dark_probe_cnt = 0;
                    g_ah_have_valid = 0;
                }
            }
            if (g_ah_in_dark_skip) {
                if (tot > 0u && hi > 0u) {
                    // Probe detected bright content returning -> wake up full neural pass with cut reset
                    g_ah_in_dark_skip = 0;
                    g_ah_dark_probe_cnt = 0;
                    g_ah_force_cut = 1;
                } else {
                    g_ah_dark_probe_cnt++;
                    if ((g_ah_dark_probe_cnt & 3u) != 0u) {
                        atomic_fetch_add_explicit(&g_ah_dark_skips, 1, memory_order_relaxed);
                        os_unfair_lock_unlock(&g_ah_lk);
                        return nil;
                    }
                    probe_only = 1;
                }
            }
        }
    }

    int slot = live ? g_ah_next_slot : AUTOHDR_OFF_SLOT;
    if (!autohdr_ensure_res_locked(live, use_ml, slot)) {
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }

    NSUInteger tw = src_w, th = src_h;
    NSUInteger gw = AUTOHDR_GRID_W, gh = AUTOHDR_GRID_H;
    autohdr_params_t *pm = (autohdr_params_t *)((uint8_t *)g_ah_param_buf.contents + (size_t)slot * AUTOHDR_PARAM_STRIDE);
    pm->crop[0] = (float)r[0] / (float)tw;
    pm->crop[1] = (float)r[1] / (float)th;
    pm->crop[2] = (float)r[2] / (float)tw;
    pm->crop[3] = (float)r[3] / (float)th;
    pm->clamp_uv[0] = ((float)r[0] + 0.5f) / (float)tw;
    pm->clamp_uv[1] = ((float)r[1] + 0.5f) / (float)th;
    pm->clamp_uv[2] = ((float)(r[0] + r[2]) - 0.5f) / (float)tw;
    pm->clamp_uv[3] = ((float)(r[1] + r[3]) - 0.5f) / (float)th;
    pm->gw = (uint32_t)gw;
    pm->gh = (uint32_t)gh;
    int do_cut = (!live) || g_ah_force_cut || !g_ah_have_valid;
    if (live) {
        static float g_ah_prev_ns;
#ifdef NVN_NATIVE_SCALE_LIVE_API
        float ns_now = mtl_native_scale_now();
#else
        float ns_now = 1.0f;
#endif
        if (g_ah_prev_ns > 0.0f && fabsf(ns_now - g_ah_prev_ns) >= 0.01f) {
            do_cut = 1;
            for (int si = 0; si < AUTOHDR_SRGB_CACHE; si++) {
                g_ah_srgb_src[si] = nil;
                g_ah_srgb_seq[si] = 0;
            }
        }
        g_ah_prev_ns = ns_now;
    }
    if (live && do_cut) {
        g_ah_ane_cut_seq = g_ah_seq + 1;
        g_ah_ane_has_luma = 0;
    }
    int crop_changed = live && (g_ah_cad_prev_r[0] != r[0] || g_ah_cad_prev_r[1] != r[1] ||
                                g_ah_cad_prev_r[2] != r[2] || g_ah_cad_prev_r[3] != r[3]);
    if (live) {
        for (int i = 0; i < 4; i++) g_ah_cad_prev_r[i] = r[i];
    }
    int cad_woke = 0;
    if (!live || do_cut || crop_changed) {
        g_ah_steady_streak = 0u;
        g_ah_cadence_phase = 0u;
        g_ah_cad_has_stat = 0;
    } else if (g_ah_stat_buf) {
        int best_s = -1;
        uint64_t best_q = 0;
        for (int s = 0; s < AUTOHDR_SLOTS; s++) {
            if (g_ah_slot_seq[s] > 0 && g_ah_slot_seq[s] <= done_seq && g_ah_slot_seq[s] > best_q) {
                best_q = g_ah_slot_seq[s];
                best_s = s;
            }
        }
        if (best_s >= 0 && best_q > g_ah_cad_last_stat_seq) {
            g_ah_cad_last_stat_seq = best_q;
            const autohdr_stat_t *st = (const autohdr_stat_t *)((const uint8_t *)g_ah_stat_buf.contents + (size_t)best_s * AUTOHDR_STAT_STRIDE);
            if (st->total_cnt > 0u) {
                uint32_t mean_q10 = st->sum_luma_q10 / st->total_cnt;
                uint32_t hi_q10 = (uint32_t)(((uint64_t)st->hi_pixels * 1024ull) / st->total_cnt);
                uint32_t sum_hi_q10 = st->sum_hi_q10 / st->total_cnt;
                if (st->cut != 0u) {
                    g_ah_steady_streak = 0u;
                    g_ah_cadence_phase = 0u;
                    cad_woke = 1;
                } else if (g_ah_cad_has_stat) {
                    int ldiff = (int)mean_q10 - (int)g_ah_cad_prev_luma_q10;
                    if (ldiff < 0) ldiff = -ldiff;
                    int hdiff = (int)hi_q10 - (int)g_ah_cad_prev_hi_q10;
                    if (hdiff < 0) hdiff = -hdiff;
                    int shdiff = (int)sum_hi_q10 - (int)g_ah_cad_prev_sum_hi_q10;
                    if (shdiff < 0) shdiff = -shdiff;
                    if (ldiff > 10 || hdiff > 14 || shdiff > 16) {
                        g_ah_steady_streak = 0u;
                        g_ah_cadence_phase = 0u;
                        cad_woke = 1;
                    } else if (g_ah_steady_streak < 1000u) {
                        g_ah_steady_streak++;
                    }
                }
                g_ah_cad_prev_luma_q10 = mean_q10;
                g_ah_cad_prev_hi_q10 = hi_q10;
                g_ah_cad_prev_sum_hi_q10 = sum_hi_q10;
                g_ah_cad_has_stat = 1;
            }
        }
    }
    if (want_ane && g_ah_stat_buf) {
        int best_s = -1;
        uint64_t best_q = 0;
        for (int s = 0; s < AUTOHDR_SLOTS; s++) {
            if (g_ah_slot_seq[s] > 0 && g_ah_slot_seq[s] <= done_seq && g_ah_slot_seq[s] > best_q) {
                best_q = g_ah_slot_seq[s];
                best_s = s;
            }
        }
        if (best_s >= 0 && best_q > g_ah_ane_last_stat_seq) {
            g_ah_ane_last_stat_seq = best_q;
            const autohdr_stat_t *st = (const autohdr_stat_t *)((const uint8_t *)g_ah_stat_buf.contents + (size_t)best_s * AUTOHDR_STAT_STRIDE);
            if (st->total_cnt > 0u) {
                uint32_t mean_q10 = st->sum_luma_q10 / st->total_cnt;
                uint32_t hi_q10 = (uint32_t)(((uint64_t)st->hi_pixels * 1024ull) / st->total_cnt);
                if (g_ah_ane_has_luma) {
                    int ldiff = (int)mean_q10 - (int)g_ah_ane_prev_luma_q10;
                    if (ldiff < 0) ldiff = -ldiff;
                    int hdiff = (int)hi_q10 - (int)g_ah_ane_prev_hi_q10;
                    if (hdiff < 0) hdiff = -hdiff;
                    if ((ldiff > 143 || hdiff > 184) && best_q > g_ah_ane_cut_seq) {
                        g_ah_ane_cut_seq = best_q;
                    }
                }
                g_ah_ane_prev_luma_q10 = mean_q10;
                g_ah_ane_prev_hi_q10 = hi_q10;
                g_ah_ane_has_luma = 1;
            }
        }
    }
    int ane_st = atomic_load_explicit(&g_ah_ane_state, memory_order_acquire);
    int ane_active = want_ane && use_mpp && (ane_st == 2) && autohdr_ane_ensure_res_locked();
    int ane_warming = want_ane && use_mpp && (ane_st == 1) && g_ah_pso_ml_pack && autohdr_ane_ensure_res_locked();
    if (live && use_mpp && !ane_active &&
        (dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) != 0u) {
        atomic_fetch_add_explicit(&g_ah_power_skips, 1, memory_order_relaxed);
        g_ah_have_valid = 0;
        g_ah_force_cut = 1;
        g_ah_steady_streak = 0u;
        g_ah_cadence_phase = 0u;
        g_ah_cad_has_stat = 0;
        autohdr_hold_reset_locked();
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }
    int ane_pack_slot = -1;
    int ane_use_slot = -1;
    uint64_t ane_use_seq = 0;
    if (ane_active) {
        int rslot = atomic_load_explicit(&g_ah_ane_ready_slot, memory_order_acquire);
        uint64_t rseq = atomic_load_explicit(&g_ah_ane_ready_seq, memory_order_acquire);
        if (rslot >= 0 && rslot < 2 && !do_cut && rseq > 0 &&
            rseq > g_ah_ane_consumed_seq && rseq >= g_ah_ane_cut_seq &&
            !atomic_load_explicit(&g_ah_ane_busy[rslot], memory_order_acquire)) {
            ane_use_slot = rslot;
            ane_use_seq = rseq;
        }
        int pref = (rslot >= 0 && rslot < 2) ? (rslot ^ 1) : (g_ah_ane_next_slot & 1);
        if (!atomic_load_explicit(&g_ah_ane_busy[pref], memory_order_acquire)) {
            ane_pack_slot = pref;
        } else if (!atomic_load_explicit(&g_ah_ane_busy[pref ^ 1], memory_order_acquire)) {
            ane_pack_slot = pref ^ 1;
        }
        if (ane_pack_slot >= 0) {
            g_ah_ane_next_slot = ane_pack_slot ^ 1;
        }
    } else if (ane_warming) {
        int pref = g_ah_ane_next_slot & 1;
        if (!atomic_load_explicit(&g_ah_ane_busy[pref], memory_order_acquire)) {
            ane_pack_slot = pref;
            g_ah_ane_next_slot = pref ^ 1;
        }
    }
    uint32_t ah_cad = live ? dm_gov_autohdr_cadence() : 1u;
    int mpp_cad_skip = 0;
    if (live && ah_cad >= 2u && !do_cut && !probe_only && !cad_woke &&
        g_ah_have_valid && g_ah_steady_streak >= 4u) {
        g_ah_cadence_phase++;
        if ((g_ah_cadence_phase % ah_cad) != 0u) {
            if (ane_active && g_ah_gain[g_ah_cur_ring] != nil) {
                // Planned ANE cadence skip: reuse valid prior g_ah_gain without requiring ane_use_slot >= 0,
                // avoiding false Wave B1 ane_miss_hold_eligible GPU work and g_ah_hold_weight_bits dimming.
                ane_pack_slot = -1;
                mpp_cad_skip = 1;
            } else if (use_mpp && !ane_active && !ane_warming) {
                mpp_cad_skip = 1;
            }
        }
    }
    // Wave B1: evaluate bounded cool-device ANE deadline-miss hold eligibility before encoding.
    int ane_miss_hold_eligible = 0;
    int ane_miss_inval_cut = 0;
    if (live && ane_active && ane_use_slot < 0 && !probe_only && !mpp_cad_skip) {
        int th_now = nx_thermal_level_now();
        int geom_bad = autohdr_hold_geom_changed_locked(src_w, src_h, r);
        int loading = (dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS);
        int stat_cut = cad_woke || (g_ah_ane_cut_seq > g_ah_last_valid_seq);
        if (do_cut || !g_ah_have_valid || g_ah_in_dark_skip || stat_cut || loading || geom_bad || th_now > 0) {
            if (g_ah_hold_miss_frames > 0 || g_ah_hold_expired_latch) {
                atomic_fetch_add_explicit(&g_ah_hold_cut_inval, 1, memory_order_relaxed);
            }
            ane_miss_inval_cut = (stat_cut || loading || geom_bad);
            autohdr_hold_reset_locked();
        } else {
            ane_miss_hold_eligible = 1;
        }
    }
    int src_is_linear = 0;
    MTLResourceID use_src_rid = autohdr_srgb_src_rid_locked(src_tex, src_rid, live, done_seq, g_ah_seq + 1, &src_is_linear);
    int fuse_box = (!probe_only && !mpp_cad_skip && g_ah_box != nil);
    int smooth_cut = do_cut || ane_miss_inval_cut || (live && !ane_miss_hold_eligible && g_ah_hold_expired_latch);
    pm->ml_stride = (uint32_t)((ane_active || ane_warming)
        ? (nvn_ane_eval_f16_strided ? AH_ANE_STRIDE : AUTOHDR_GRID_W)
        : (g_ah_ml_stride ? g_ah_ml_stride : ((gw + 63ul) & ~63ul)));
    pm->flags = (smooth_cut ? 1u : 0u) | ((live && g_ah_has_prev_stat) ? 2u : 0u) |
                (src_is_linear ? 4u : 0u) | (fuse_box ? 8u : 0u);

    NSUInteger cur_stat_off = (NSUInteger)slot * AUTOHDR_STAT_STRIDE;
    int prev_slot = (live && g_ah_has_prev_stat) ? g_ah_prev_stat_slot : slot;
    NSUInteger prev_stat_off = (NSUInteger)prev_slot * AUTOHDR_STAT_STRIDE;
    uint64_t cur_stat_gpu = g_ah_stat_buf.gpuAddress + cur_stat_off;
    uint64_t prev_stat_gpu = g_ah_stat_buf.gpuAddress + prev_stat_off;
    uint64_t param_gpu = g_ah_param_buf.gpuAddress + (NSUInteger)slot * AUTOHDR_PARAM_STRIDE;

    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (!ce) {
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }

    // Wave 61 barrier diet: drop redundant MTL4VisibilityOptionResourceAlias when src_tex is a standalone non-aliased texture.
    int src_standalone = 0;
    if (src_tex) {
        id<MTLTexture> sroot = src_tex;
        while (sroot.parentTexture) sroot = sroot.parentTexture;
        src_standalone = (!sroot.heap && !sroot.buffer && !sroot.isSparse);
    }
    MTL4VisibilityOptions start_vis = src_standalone ? MTL4VisibilityOptionDevice : resource_vis();

    // Zero-blit stat-slot clear: when the target live slot is GPU-idle (no pending write or prev_stat read),
    // zero its shared AutoHdrStat directly on CPU and skip fillBuffer + Blit->Dispatch barrier.
    int cpu_clear = live && (g_ah_slot_seq[slot] <= done_seq) && (g_ah_slot_use_seq[slot] <= done_seq);
    if (cpu_clear) {
        memset((uint8_t *)g_ah_stat_buf.contents + cur_stat_off, 0, sizeof(autohdr_stat_t));
        atomic_fetch_add_explicit(&g_ah_cpu_stat_clears, 1, memory_order_relaxed);
        [ce barrierAfterQueueStages:MTLStageAll
                       beforeStages:MTLStageDispatch
                  visibilityOptions:start_vis];
    } else {
        [ce barrierAfterQueueStages:MTLStageAll
                       beforeStages:(MTLStageBlit | MTLStageDispatch)
                  visibilityOptions:start_vis];
        [ce fillBuffer:g_ah_stat_buf range:NSMakeRange(cur_stat_off, sizeof(autohdr_stat_t)) value:0];
        [ce barrierAfterEncoderStages:MTLStageBlit
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];
    }

    id<MTL4ArgumentTable> at = g_ah_at[slot];
    [ce setArgumentTable:at];
    [at setTexture:use_src_rid atIndex:0];
    [at setTexture:g_ah_feat0.gpuResourceID atIndex:1];
    if (g_ah_box) [at setTexture:g_ah_box.gpuResourceID atIndex:2];
    [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
    [at setAddress:cur_stat_gpu atIndex:0];
    [at setAddress:param_gpu atIndex:1];
    [ce setComputePipelineState:g_ah_pso_down];
    [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    if (probe_only || mpp_cad_skip) {
        [ce barrierAfterStages:MTLStageDispatch
             beforeQueueStages:MTLStageAll
             visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        uint64_t seq = ++g_ah_seq;
        g_ah_slot_seq[slot] = seq;
        g_ah_slot_use_seq[slot] = seq;
        g_ah_next_slot = (slot + 1) % AUTOHDR_SLOTS;
        g_ah_prev_stat_slot = slot;
        g_ah_has_prev_stat = 1;
        g_ah_last_used_ns = now_ns();
        if (out_slot_seq) *out_slot_seq = seq;
        if (probe_only) {
            atomic_fetch_add_explicit(&g_ah_probe_dispatches, 1, memory_order_relaxed);
            os_unfair_lock_unlock(&g_ah_lk);
            return nil;
        }
        atomic_fetch_add_explicit(&g_ah_cadence_skips, 1, memory_order_relaxed);
        id<MTLTexture> keep = g_ah_gain[g_ah_cur_ring];
        os_unfair_lock_unlock(&g_ah_lk);
        return keep;
    }

    int prev_ring = g_ah_cur_ring;
    int next_ring = live ? (prev_ring ^ 1) : prev_ring;
    id<MTLTexture> gain_prev = live ? g_ah_gain[prev_ring] : g_ah_gain_off;
    id<MTLTexture> gain_cur = live ? g_ah_gain[next_ring] : g_ah_gain_off;
    NSUInteger cw = AUTOHDR_COARSE_W, ch = AUTOHDR_COARSE_H;

    if (ane_miss_hold_eligible) {
        if (ane_pack_slot >= 0) {
            if (!fuse_box) {
                if (autohdr_box_pso_locked()) {
                    [ce barrierAfterEncoderStages:MTLStageDispatch
                              beforeEncoderStages:MTLStageDispatch
                                visibilityOptions:MTL4VisibilityOptionDevice];
                    [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
                    [at setTexture:g_ah_box.gpuResourceID atIndex:1];
                    [at setAddress:param_gpu atIndex:0];
                    [ce setComputePipelineState:g_ah_pso_box];
                    [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
                       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                }
            }
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
            [at setTexture:g_ah_box.gpuResourceID atIndex:4];
            [at setAddress:param_gpu atIndex:0];
            [ce setComputePipelineState:g_ah_pso_coarse];
            [ce dispatchThreadgroups:MTLSizeMake((cw + 15ul) / 16ul, (ch + 15ul) / 16ul, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
            [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
            [at setAddress:g_ah_ane_in[ane_pack_slot].gpuAddress atIndex:0];
            [at setAddress:param_gpu atIndex:1];
            [at setAddress:cur_stat_gpu atIndex:2];
            [ce setComputePipelineState:g_ah_pso_ml_pack];
            [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
        [ce barrierAfterStages:MTLStageDispatch
             beforeQueueStages:MTLStageAll
             visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        uint64_t now_t = now_ns();
        uint64_t seq = ++g_ah_seq;
        g_ah_slot_seq[slot] = seq;
        g_ah_slot_use_seq[slot] = seq;
        if (ane_pack_slot >= 0) {
            atomic_store_explicit(&g_ah_ane_busy[ane_pack_slot], 1, memory_order_release);
            g_ah_ane_seq[ane_pack_slot] = seq;
        }
        g_ah_next_slot = (slot + 1) % AUTOHDR_SLOTS;
        g_ah_prev_stat_slot = slot;
        g_ah_has_prev_stat = 1;
        g_ah_last_used_ns = now_t;
        if (out_slot_seq) *out_slot_seq = seq;
        // Age strictly from g_ah_last_valid_ns; repeated misses MUST NOT renew the hold.
        uint64_t age_ns = (g_ah_last_valid_ns && now_t >= g_ah_last_valid_ns) ? (now_t - g_ah_last_valid_ns) : 0ull;
        uint32_t next_miss = g_ah_hold_miss_frames + 1u;
        if (!g_ah_hold_expired_latch && age_ns <= AUTOHDR_HOLD_MAX_NS && next_miss <= AUTOHDR_HOLD_MAX_FRAMES) {
            g_ah_hold_miss_frames = next_miss;
            atomic_fetch_add_explicit(&g_ah_hold_hits, 1, memory_order_relaxed);
            float t_h = fmaxf((float)age_ns / (float)AUTOHDR_HOLD_MAX_NS,
                              (float)next_miss / (float)(AUTOHDR_HOLD_MAX_FRAMES + 1u));
            float u = fminf(fmaxf((t_h - 0.10f) / 0.90f, 0.0f), 1.0f);
            float w = fmaxf(1.0f - u * u * (3.0f - 2.0f * u), 0.02f);
            autohdr_hold_set_weight(w);
            id<MTLTexture> keep = g_ah_gain[g_ah_cur_ring];
            os_unfair_lock_unlock(&g_ah_lk);
            return keep;
        }
        if (!g_ah_hold_expired_latch) {
            atomic_fetch_add_explicit(&g_ah_hold_expired, 1, memory_order_relaxed);
        }
        g_ah_hold_expired_latch = 1;
        g_ah_hold_miss_frames = next_miss;
        autohdr_hold_set_weight(0.0f);
        os_unfair_lock_unlock(&g_ah_lk);
        return nil;
    }

    // Wave 61: autohdr_downsample writes g_ah_box directly when fuse_box is set, skipping the separate g_ah_pso_box dispatch & barrier.
    if (!fuse_box) {
        if (autohdr_box_pso_locked()) {
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_box.gpuResourceID atIndex:1];
            [at setAddress:param_gpu atIndex:0];
            [ce setComputePipelineState:g_ah_pso_box];
            [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
    }

    // Wide-field multi-scale optical-bloom vs 2D-UI/portrait context (60x34, 12 threadgroups)
    [ce barrierAfterEncoderStages:MTLStageDispatch
              beforeEncoderStages:MTLStageDispatch
                visibilityOptions:MTL4VisibilityOptionDevice];
    [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
    [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
    [at setTexture:g_ah_box.gpuResourceID atIndex:4];
    [at setAddress:param_gpu atIndex:0];
    [ce setComputePipelineState:g_ah_pso_coarse];
    [ce dispatchThreadgroups:MTLSizeMake((cw + 15ul) / 16ul, (ch + 15ul) / 16ul, 1)
       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    if (use_mpp) {
        if (ane_pack_slot >= 0) {
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
            [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
            [at setAddress:g_ah_ane_in[ane_pack_slot].gpuAddress atIndex:0];
            [at setAddress:param_gpu atIndex:1];
            [at setAddress:cur_stat_gpu atIndex:2];
            [ce setComputePipelineState:g_ah_pso_ml_pack];
            [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        }
        if (ane_use_slot >= 0) {
            // Steady-state dedicated ANE hit: skip autohdr_mpp_gain on GPU; apply current-frame feat0+coarse anti-blotch gates!
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_gain_raw.gpuResourceID atIndex:1];
            [at setTexture:g_ah_coarse.gpuResourceID atIndex:2];
            [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
            [at setAddress:g_ah_ane_out[ane_use_slot].gpuAddress atIndex:0];
            [at setAddress:param_gpu atIndex:1];
            [ce setComputePipelineState:g_ah_pso_ml_apply];
            [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
               threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            atomic_fetch_add_explicit(&g_ah_ane_hits, 1, memory_order_relaxed);
        } else {
            if (!autohdr_mpp_init_locked()) {
                [ce endEncoding];
                os_unfair_lock_unlock(&g_ah_lk);
                return nil;
            }
            if (ane_active) atomic_fetch_add_explicit(&g_ah_ane_fallbacks, 1, memory_order_relaxed);
            [ce barrierAfterEncoderStages:MTLStageDispatch
                      beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
            [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
            [at setTexture:g_ah_gain_raw.gpuResourceID atIndex:2];
            [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
            [at setAddress:g_ah_mpp_wbuf.gpuAddress atIndex:0];
            [at setAddress:param_gpu atIndex:1];
            [at setAddress:cur_stat_gpu atIndex:2];
            [ce setComputePipelineState:g_ah_pso_mpp];
            [ce dispatchThreadgroups:MTLSizeMake((gw + 7ul) / 8ul, (gh + 7ul) / 8ul, 1)
               threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
            atomic_fetch_add_explicit(&g_ah_mpp_dispatches, 1, memory_order_relaxed);
        }

        [ce barrierAfterEncoderStages:MTLStageDispatch
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
        [at setTexture:g_ah_gain_raw.gpuResourceID atIndex:1];
        [at setTexture:gain_prev.gpuResourceID atIndex:2];
        [at setTexture:gain_cur.gpuResourceID atIndex:3];
        [at setAddress:param_gpu atIndex:0];
        [at setAddress:cur_stat_gpu atIndex:1];
        [at setAddress:prev_stat_gpu atIndex:2];
        [ce setComputePipelineState:g_ah_pso_smooth];
        [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [ce barrierAfterStages:MTLStageDispatch
             beforeQueueStages:MTLStageAll
             visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
    } else {
        [ce barrierAfterEncoderStages:MTLStageDispatch
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
        [at setTexture:g_ah_coarse.gpuResourceID atIndex:1];
        [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
        [at setAddress:g_ah_ml_in_buf[slot].gpuAddress atIndex:0];
        [at setAddress:param_gpu atIndex:1];
        [at setAddress:cur_stat_gpu atIndex:2];
        [ce setComputePipelineState:g_ah_pso_ml_pack];
        [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce barrierAfterStages:MTLStageDispatch
             beforeQueueStages:MTLStageMachineLearning
             visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];

        id<MTL4MachineLearningCommandEncoder> mle = [cb machineLearningCommandEncoder];
        if (!mle) {
            os_unfair_lock_unlock(&g_ah_lk);
            return nil;
        }
        id<MTL4ArgumentTable> mlat = g_ah_ml_at[slot];
        [mle setPipelineState:g_ah_ml_pso];
        [mle setArgumentTable:mlat];
        [mlat setResource:g_ah_ml_in_ten[slot].gpuResourceID atBufferIndex:0];
        [mlat setResource:g_ah_ml_out_ten[slot].gpuResourceID atBufferIndex:1];
        [mle dispatchNetworkWithIntermediatesHeap:g_ah_ml_heap];
        [mle barrierAfterStages:MTLStageMachineLearning
              beforeQueueStages:MTLStageDispatch
              visibilityOptions:MTL4VisibilityOptionDevice];
        [mle endEncoding];

        ce = [cb computeCommandEncoder];
        if (!ce) {
            os_unfair_lock_unlock(&g_ah_lk);
            return nil;
        }
        [ce setArgumentTable:at];
        [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
        [at setTexture:g_ah_gain_raw.gpuResourceID atIndex:1];
        [at setTexture:g_ah_coarse.gpuResourceID atIndex:2];
        [at setSamplerState:g_ah_samp.gpuResourceID atIndex:0];
        [at setAddress:g_ah_ml_out_buf[slot].gpuAddress atIndex:0];
        [at setAddress:param_gpu atIndex:1];
        [ce setComputePipelineState:g_ah_pso_ml_apply];
        [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [ce barrierAfterEncoderStages:MTLStageDispatch
                  beforeEncoderStages:MTLStageDispatch
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:g_ah_feat0.gpuResourceID atIndex:0];
        [at setTexture:g_ah_gain_raw.gpuResourceID atIndex:1];
        [at setTexture:gain_prev.gpuResourceID atIndex:2];
        [at setTexture:gain_cur.gpuResourceID atIndex:3];
        [at setAddress:param_gpu atIndex:0];
        [at setAddress:cur_stat_gpu atIndex:1];
        [at setAddress:prev_stat_gpu atIndex:2];
        [ce setComputePipelineState:g_ah_pso_smooth];
        [ce dispatchThreadgroups:MTLSizeMake((gw + 15ul) / 16ul, (gh + 15ul) / 16ul, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

        [ce barrierAfterStages:MTLStageDispatch
             beforeQueueStages:MTLStageAll
             visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        atomic_fetch_add_explicit(&g_ah_ml_dispatches, 1, memory_order_relaxed);
    }

    if (live) {
        uint64_t now_t = now_ns();
        uint64_t seq = ++g_ah_seq;
        g_ah_slot_seq[slot] = seq;
        g_ah_slot_use_seq[slot] = seq;
        if (ane_use_slot >= 0 && ane_use_seq > g_ah_ane_consumed_seq) {
            g_ah_ane_consumed_seq = ane_use_seq;
        }
        if (ane_pack_slot >= 0) {
            atomic_store_explicit(&g_ah_ane_busy[ane_pack_slot], 1, memory_order_release);
            g_ah_ane_seq[ane_pack_slot] = seq;
        }
        if (g_ah_has_prev_stat && g_ah_slot_use_seq[prev_slot] < seq) {
            g_ah_slot_use_seq[prev_slot] = seq;
        }
        g_ah_next_slot = (slot + 1) % AUTOHDR_SLOTS;
        g_ah_cur_ring = next_ring;
        g_ah_have_valid = 1;
        g_ah_prev_stat_slot = slot;
        g_ah_has_prev_stat = 1;
        g_ah_force_cut = 0;
        g_ah_live_frames++;
        // Record valid map provenance & ramp smoothly back from an expired hold.
        if (g_ah_hold_expired_latch) {
            g_ah_hold_expired_latch = 0;
            g_ah_hold_recover_rem = 3u;
        }
        g_ah_last_valid_ns = now_t;
        g_ah_last_valid_seq = seq;
        g_ah_last_valid_w = src_w;
        g_ah_last_valid_h = src_h;
        memcpy(g_ah_last_valid_r, r, sizeof g_ah_last_valid_r);
        g_ah_hold_miss_frames = 0;
        if (g_ah_hold_recover_rem > 0u) {
            static const float k_rec_w[3] = {0.85f, 0.65f, 0.40f};
            uint32_t ri = g_ah_hold_recover_rem > 3u ? 2u : (g_ah_hold_recover_rem - 1u);
            autohdr_hold_set_weight(k_rec_w[ri]);
            g_ah_hold_recover_rem--;
        } else {
            autohdr_hold_set_weight(1.0f);
        }
        g_ah_last_used_ns = now_t;
        if (out_slot_seq) *out_slot_seq = seq;
    } else {
        if (out_slot_seq) *out_slot_seq = 0;
        g_ah_last_used_ns = now_ns();
    }
    os_unfair_lock_unlock(&g_ah_lk);
    return gain_cur;
}

static __thread void *t_ah_src_tex_ptr;
static inline void autohdr_neural_set_src_tex(id<MTLTexture> src_tex) {
    t_ah_src_tex_ptr = (__bridge void *)src_tex;
}
static id<MTLTexture> autohdr_neural_encode(id<MTL4CommandBuffer> cb, MTLResourceID src_rid,
                                            NSUInteger src_w, NSUInteger src_h,
                                            const NSUInteger r[4], int live, int reuse_only,
                                            uint64_t *out_slot_seq) {
    id<MTLTexture> src_tex = (__bridge id<MTLTexture>)t_ah_src_tex_ptr;
    t_ah_src_tex_ptr = NULL;
    return autohdr_neural_encode_tex(cb, src_tex, src_rid, src_w, src_h, r, live, reuse_only, out_slot_seq);
}

static _Thread_local int t_ah_release_require_idle;
static _Thread_local int t_ah_release_skipped;

static void autohdr_neural_release_now(int drop_ml_pso) {
    int require_idle = t_ah_release_require_idle;
    t_ah_release_skipped = 0;
    os_unfair_lock_lock(&g_ah_lk);
    if (require_idle) {
        int idle = atomic_load_explicit(&g_ah_done_seq, memory_order_acquire) >= g_ah_seq &&
                   atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire) == 0 &&
                   !atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire) &&
                   !atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire);
        if (!idle) {
            os_unfair_lock_unlock(&g_ah_lk);
            t_ah_release_skipped = 1;
            return;
        }
    }
    int dropped = 0;
    for (int i = 0; i < AUTOHDR_SRGB_CACHE; i++) {
        g_ah_srgb_src[i] = nil;
        g_ah_srgb_seq[i] = 0;
        if (g_ah_srgb_view[i]) { res_remove(g_ah_srgb_view[i]); g_ah_srgb_view[i] = nil; dropped = 1; }
    }
    if (g_ah_feat0) { res_remove(g_ah_feat0); g_ah_feat0 = nil; dropped = 1; }
    if (g_ah_box) { res_remove(g_ah_box); g_ah_box = nil; dropped = 1; }
    if (g_ah_coarse) { res_remove(g_ah_coarse); g_ah_coarse = nil; dropped = 1; }
    if (g_ah_gain_raw) { res_remove(g_ah_gain_raw); g_ah_gain_raw = nil; dropped = 1; }
    for (int i = 0; i < 2; i++) {
        if (g_ah_gain[i]) { res_remove(g_ah_gain[i]); g_ah_gain[i] = nil; dropped = 1; }
    }
    if (g_ah_gain_off) { res_remove(g_ah_gain_off); g_ah_gain_off = nil; dropped = 1; }
    if (g_ah_stat_buf) { res_remove(g_ah_stat_buf); g_ah_stat_buf = nil; dropped = 1; }
    if (g_ah_param_buf) { res_remove(g_ah_param_buf); g_ah_param_buf = nil; dropped = 1; }
    if (g_ah_ml_heap) { res_remove(g_ah_ml_heap); g_ah_ml_heap = nil; dropped = 1; }
    atomic_fetch_add_explicit(&g_ah_ane_gen, 1, memory_order_acq_rel);
    atomic_store_explicit(&g_ah_ane_ready_slot, -1, memory_order_release);
    atomic_store_explicit(&g_ah_ane_ready_seq, 0, memory_order_release);
    if ((g_ah_ane_in[0] || g_ah_ane_in[1] || g_ah_ane_out[0] || g_ah_ane_out[1]) &&
        g_ah_ane_model && nvn_ane_clear_cache) {
        nvn_ane_clear_cache(g_ah_ane_model);
    }
    for (int s = 0; s < 2; s++) {
        g_ah_ane_seq[s] = 0;
        if (g_ah_ane_in[s]) { res_remove(g_ah_ane_in[s]); g_ah_ane_in[s] = nil; dropped = 1; }
        if (g_ah_ane_out[s]) { res_remove(g_ah_ane_out[s]); g_ah_ane_out[s] = nil; dropped = 1; }
    }
    g_ah_ane_cut_seq = 0;
    g_ah_ane_consumed_seq = 0;
    g_ah_ane_last_stat_seq = 0;
    g_ah_ane_has_luma = 0;
    autohdr_hold_reset_locked();
    g_ah_steady_streak = 0u;
    g_ah_cadence_phase = 0u;
    g_ah_cad_last_stat_seq = 0u;
    g_ah_cad_has_stat = 0;
    memset(g_ah_cad_prev_r, 0, sizeof g_ah_cad_prev_r);
    for (int i = 0; i < AUTOHDR_TOTAL_SLOTS; i++) {
        if (g_ah_ml_in_ten[i]) { res_remove(g_ah_ml_in_ten[i]); g_ah_ml_in_ten[i] = nil; dropped = 1; }
        if (g_ah_ml_out_ten[i]) { res_remove(g_ah_ml_out_ten[i]); g_ah_ml_out_ten[i] = nil; dropped = 1; }
        if (g_ah_ml_in_buf[i]) { res_remove(g_ah_ml_in_buf[i]); g_ah_ml_in_buf[i] = nil; dropped = 1; }
        if (g_ah_ml_out_buf[i]) { res_remove(g_ah_ml_out_buf[i]); g_ah_ml_out_buf[i] = nil; dropped = 1; }
    }
    if (drop_ml_pso && g_ah_ml_pso) {
        g_ah_ml_pso = nil;
        dropped = 1;
    }
    nvn_ane_model_t *m_drop = NULL;
    dispatch_queue_t q_drop = nil;
    if (drop_ml_pso &&
        atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) == 2 &&
        !atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire) &&
        !atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire)) {
        m_drop = g_ah_ane_model;
        g_ah_ane_model = NULL;
        q_drop = g_ah_ane_q ? g_ah_ane_q : g_ah_ane_load_q;
        atomic_store_explicit(&g_ah_ane_state, 0, memory_order_release);
    }
    for (int i = 0; i < AUTOHDR_SLOTS; i++) {
        g_ah_slot_seq[i] = 0;
        g_ah_slot_use_seq[i] = 0;
    }
    g_ah_have_valid = 0;
    g_ah_has_prev_stat = 0;
    g_ah_prev_stat_slot = 0;
    g_ah_next_slot = 0;
    g_ah_in_dark_skip = 0;
    g_ah_dark_probe_cnt = 0;
    g_ah_live_frames = 0;
    g_ah_force_cut = 1;
    os_unfair_lock_unlock(&g_ah_lk);
    if (dropped) res_commit();
    if (m_drop) dm_gov_note_ah_ane(0u);
    if (m_drop) dm_gov_note_autohdr_ane(0);
    if (m_drop && nvn_ane_free) {
        if (q_drop) {
            dispatch_async(q_drop, ^{ @autoreleasepool {
                nvn_ane_free(m_drop);
                MLOG("present: neural Auto-HDR AutoHdrGainNet unloaded on background trim (will reload from cache on demand)");
            } });
        } else {
            nvn_ane_free(m_drop);
            MLOG("present: neural Auto-HDR AutoHdrGainNet unloaded on background trim (will reload from cache on demand)");
        }
    }
}

static inline int autohdr_neural_trim_pending(void) {
    return atomic_load_explicit(&g_ah_trim_pending, memory_order_acquire) != 0;
}

static void autohdr_neural_release_idle(void) {
    if (!autohdr_neural_trim_pending()) return;
    os_unfair_lock_lock(&g_ah_lk);
    int idle = atomic_load_explicit(&g_ah_done_seq, memory_order_acquire) >= g_ah_seq &&
               atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire) == 0 &&
               !atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire) &&
               !atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire);
    int run = idle && atomic_exchange_explicit(&g_ah_trim_pending, 0, memory_order_acq_rel);
    os_unfair_lock_unlock(&g_ah_lk);
    if (run) {
        int drop_ane = atomic_exchange_explicit(&g_ah_trim_drop_ane, 0, memory_order_acq_rel);
        t_ah_release_require_idle = 1;
        if (drop_ane) {
            autohdr_neural_release_now(1);
        } else {
            autohdr_neural_release_now(0);
        }
        t_ah_release_require_idle = 0;
        if (t_ah_release_skipped) {
            if (drop_ane) atomic_store_explicit(&g_ah_trim_drop_ane, 1, memory_order_release);
            atomic_store_explicit(&g_ah_trim_pending, 1, memory_order_release);
        }
    }
}

static void autohdr_neural_trim(int bg) {
    if (bg == 2) {
        // Foreground TRIM_CRIT: immediately purge completed sRGB views and reclaim idle/stepped-aside scratch.
        os_unfair_lock_lock(&g_ah_lk);
        uint64_t done_seq = atomic_load_explicit(&g_ah_done_seq, memory_order_acquire);
        int dropped = 0;
        for (int i = 0; i < AUTOHDR_SRGB_CACHE; i++) {
            if (g_ah_srgb_view[i] && g_ah_srgb_seq[i] <= done_seq) {
                res_remove(g_ah_srgb_view[i]);
                g_ah_srgb_view[i] = nil;
                g_ah_srgb_src[i] = nil;
                g_ah_srgb_seq[i] = 0;
                dropped = 1;
            }
        }
        uint64_t now_t = now_ns();
        int stepped_or_idle = atomic_load_explicit(&g_ah_stepped_aside, memory_order_relaxed) != 0 ||
                              (g_ah_last_used_ns != 0 && now_t > g_ah_last_used_ns &&
                               (now_t - g_ah_last_used_ns) >= 1000000000ull);
        int gpu_idle = done_seq >= g_ah_seq &&
                       atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire) == 0 &&
                       !atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire) &&
                       !atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire);
        os_unfair_lock_unlock(&g_ah_lk);
        if (dropped) res_commit();
        if (stepped_or_idle) {
            if (gpu_idle) {
                t_ah_release_require_idle = 1;
                autohdr_neural_release_now(0);
                t_ah_release_require_idle = 0;
                if (t_ah_release_skipped) atomic_store_explicit(&g_ah_trim_pending, 1, memory_order_release);
            } else {
                atomic_store_explicit(&g_ah_trim_pending, 1, memory_order_release);
            }
        }
        return;
    }
    if (!bg) {
        atomic_store_explicit(&g_ah_trim_pending, 1, memory_order_release);
        return;
    }
    atomic_store_explicit(&g_ah_trim_pending, 0, memory_order_relaxed);
    atomic_store_explicit(&g_ah_trim_drop_ane, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_ah_ane_gen, 1, memory_order_acq_rel);
    os_unfair_lock_lock(&g_ah_lk);
    dispatch_queue_t lq = g_ah_ane_load_q;
    dispatch_queue_t eq = g_ah_ane_q;
    os_unfair_lock_unlock(&g_ah_lk);
    int on_load_q = dispatch_get_specific(k_ah_ane_load_q_key) == k_ah_ane_load_q_key;
    int on_ane_q = dispatch_get_specific(k_ah_ane_q_key) == k_ah_ane_q_key;
    if (lq && !on_load_q && !on_ane_q) {
        dispatch_sync(lq, ^{});
    }
    if (eq && !on_ane_q) {
        dispatch_sync(eq, ^{});
    }
    autohdr_neural_release_now(1);
}

static void autohdr_neural_note_native_hdr(int native_hdr) {
    if (native_hdr) {
        uint32_t streak = native_hdr >= 2
            ? 2u
            : (atomic_fetch_add_explicit(&g_ah_native_hdr_streak, 1u, memory_order_relaxed) + 1u);
        if (streak >= 2u) {
            atomic_store_explicit(&g_ah_native_hdr_active, 1, memory_order_release);
            dm_gov_note_autohdr_ane(0);
            int need_release = atomic_load_explicit(&g_ah_ane_state, memory_order_acquire) == 2;
            if (!need_release) {
                os_unfair_lock_lock(&g_ah_lk);
                need_release = (g_ah_feat0 != nil || g_ah_gain[0] != nil || g_ah_ane_in[0] != nil);
                os_unfair_lock_unlock(&g_ah_lk);
            }
            if (need_release) {
                atomic_store_explicit(&g_ah_trim_drop_ane, 1, memory_order_release);
                atomic_store_explicit(&g_ah_trim_pending, 1, memory_order_release);
                autohdr_neural_release_idle();
            }
        }
    } else {
        atomic_store_explicit(&g_ah_native_hdr_streak, 0u, memory_order_relaxed);
        atomic_store_explicit(&g_ah_native_hdr_active, 0, memory_order_release);
    }
}
