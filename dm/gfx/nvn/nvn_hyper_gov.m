// Dedicated Apple Neural Engine (ANE, 0% GPU) runtime for Wave 54 HyperGovAneNet.
// Executes static FP16 BC1S [1, 16, 1, 16] -> [1, 12, 1, 1] temporal inference asynchronously
// on a QOS_CLASS_UTILITY serial queue via nvn_ane.h (MLComputeUnitsCPUAndNeuralEngine), with an
// exact FP16 C Conv2d mirror for zero-blind-gap evaluation during cold load or background reload.
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>

#include "../../host/dm_gov.h"
#include "nvn_hyper_gov_pkg.h"

static inline float hgov_f16_to_f32(uint16_t bits) {
#if defined(__FLT16_MANT_DIG__)
    _Float16 h;
    memcpy(&h, &bits, sizeof(h));
    float f = (float)h;
    return isfinite(f) ? f : 0.0f;
#else
    uint32_t s = (uint32_t)(bits & 0x8000u) << 16;
    uint32_t e = (bits >> 10) & 0x1fu;
    uint32_t m = bits & 0x03ffu;
    uint32_t v;
    if (e == 0u) {
        if (m == 0u) v = s;
        else {
            float fm = (float)m * (1.0f / 16777216.0f);
            return s ? -fm : fm;
        }
    } else if (e == 31u) {
        return 0.0f;
    } else {
        v = s | ((e + 112u) << 23) | (m << 13);
    }
    float f;
    memcpy(&f, &v, sizeof(f));
    return isfinite(f) ? f : 0.0f;
#endif
}

static inline float hgov_silu(float x) {
    if (x > 20.0f) return x;
    if (x < -20.0f) return 0.0f;
    return x / (1.0f + expf(-x));
}

uint32_t nvn_hyper_gov_pkg_hash32(void) {
    return HYPER_GOV_ANE_PKG_HASH32;
}

// Exact C FP16-weight mirror of HyperGovAneNet (< 3 us on Apple Silicon) for zero-blind-gap startup/fallback.
int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                               float out_y12[NX_GOV_OUT_DIM]) {
    if (!in_bc1s_f16 || !out_y12) return 0;
    float x0[16][16];
    float h1[32][16];
    float h2[32][16];
    float h3[32][16];
    float hp[32];
    float hm[32];

    for (int c = 0; c < 16; c++) {
        for (int t = 0; t < 16; t++) {
            float v = hgov_f16_to_f32(in_bc1s_f16[c * 16 + t]);
            if (v < 0.0f) v = 0.0f;
            if (v > 1.0f) v = 1.0f;
            x0[c][t] = v;
        }
    }

    // c1: Conv2d(16, 32, k=(1,3), pad=(0,1)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c1_b[o]);
        for (int t = 0; t < 16; t++) {
            float acc = b;
            for (int c = 0; c < 16; c++) {
                int wbase = (o * 16 + c) * 3;
                if (t > 0) acc += x0[c][t - 1] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 0]);
                acc += x0[c][t] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 1]);
                if (t + 1 < 16) acc += x0[c][t + 1] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 2]);
            }
            h1[o][t] = hgov_silu(acc);
        }
    }

    // c2: Conv2d(32, 32, k=(1,3), dil=(1,2), pad=(0,2)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c2_b[o]);
        for (int t = 0; t < 16; t++) {
            float acc = b;
            for (int c = 0; c < 32; c++) {
                int wbase = (o * 32 + c) * 3;
                if (t >= 2) acc += h1[c][t - 2] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 0]);
                acc += h1[c][t] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 1]);
                if (t + 2 < 16) acc += h1[c][t + 2] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 2]);
            }
            h2[o][t] = hgov_silu(acc);
        }
    }

    // c3: Conv2d(32, 32, k=(1,3), dil=(1,4), pad=(0,4)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c3_b[o]);
        for (int t = 0; t < 16; t++) {
            float acc = b;
            for (int c = 0; c < 32; c++) {
                int wbase = (o * 32 + c) * 3;
                if (t >= 4) acc += h2[c][t - 4] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 0]);
                acc += h2[c][t] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 1]);
                if (t + 4 < 16) acc += h2[c][t + 4] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 2]);
            }
            h3[o][t] = hgov_silu(acc);
        }
    }

    // cpool: Conv2d(32, 32, k=(1,16), groups=32) + SiLU
    for (int o = 0; o < 32; o++) {
        float acc = hgov_f16_to_f32(k_hyper_gov_cpool_b[o]);
        int wbase = o * 16;
        for (int t = 0; t < 16; t++) {
            acc += h3[o][t] * hgov_f16_to_f32(k_hyper_gov_cpool_w[wbase + t]);
        }
        hp[o] = hgov_silu(acc);
    }

    // cmix: Conv2d(32, 32, k=(1,1)) + SiLU
    for (int o = 0; o < 32; o++) {
        float acc = hgov_f16_to_f32(k_hyper_gov_cmix_b[o]);
        int wbase = o * 32;
        for (int c = 0; c < 32; c++) {
            acc += hp[c] * hgov_f16_to_f32(k_hyper_gov_cmix_w[wbase + c]);
        }
        hm[o] = hgov_silu(acc);
    }

    // chead: Conv2d(32, 12, k=(1,1)) + tanh
    for (int o = 0; o < 12; o++) {
        float acc = hgov_f16_to_f32(k_hyper_gov_chead_b[o]);
        int wbase = o * 32;
        for (int c = 0; c < 32; c++) {
            acc += hm[c] * hgov_f16_to_f32(k_hyper_gov_chead_w[wbase + c]);
        }
        float v = tanhf(acc);
        if (!isfinite(v)) v = 0.0f;
        if (v < -1.0f) v = -1.0f;
        if (v > 1.0f) v = 1.0f;
        out_y12[o] = v;
    }
    return 1;
}

typedef struct hgov_ane_rt {
    dispatch_queue_t q;
    nvn_ane_model_t *model;
    _Atomic int      busy;
    _Atomic int      failed;
    _Atomic uint32_t gen;
    _Atomic uint32_t out_seqlock; // even = stable, odd = writer active
    _Atomic uint32_t out_seq;
    _Atomic uint64_t eval_count;
    _Alignas(64) uint16_t in_stage[NX_GOV_CHANNELS * NX_GOV_WINDOW];
    _Alignas(64) uint16_t out_stage[NX_GOV_OUT_DIM];
    float            out_y12[NX_GOV_OUT_DIM];
} hgov_ane_rt_t;

static hgov_ane_rt_t g_hgov_rt;
static const char *const k_hgov_q_key = "nx18.hypergov.ane";

static void hgov_ensure_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_hgov_rt.q = dispatch_queue_create("nx18.hypergov.ane", attr);
        dispatch_queue_set_specific(g_hgov_rt.q, k_hgov_q_key, (void *)k_hgov_q_key, NULL);
#if TARGET_OS_IPHONE
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        nvn_hyper_gov_trim(3);
                    }];
#endif
    });
}

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    if (!in_bc1s_f16) return 0;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc || !nvn_ane_eval_f16 || !nvn_ane_available())
        return 0;
    if (atomic_load_explicit(&g_hgov_rt.failed, memory_order_relaxed))
        return 0;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(
            &g_hgov_rt.busy, &expected, 1, memory_order_acq_rel, memory_order_relaxed))
        return 0;

    hgov_ensure_queue();
    memcpy(g_hgov_rt.in_stage, in_bc1s_f16, sizeof(g_hgov_rt.in_stage));
    uint32_t my_gen = atomic_load_explicit(&g_hgov_rt.gen, memory_order_acquire);

    dispatch_async(g_hgov_rt.q, ^{ @autoreleasepool {
        if (atomic_load_explicit(&g_hgov_rt.gen, memory_order_acquire) != my_gen) {
            atomic_store_explicit(&g_hgov_rt.busy, 0, memory_order_release);
            return;
        }
        if (!g_hgov_rt.model) {
            g_hgov_rt.model = nvn_ane_load_mlmodelc(
                "hyper_gov",
                HYPER_GOV_ANE_PKG_HASH,
                k_hyper_gov_ane_files,
                HYPER_GOV_ANE_PKG_FILE_COUNT);
            if (!g_hgov_rt.model) {
                atomic_store_explicit(&g_hgov_rt.failed, 1, memory_order_release);
                atomic_store_explicit(&g_hgov_rt.busy, 0, memory_order_release);
                return;
            }
        }
        const int in_shape[4] = {1, NX_GOV_CHANNELS, 1, NX_GOV_WINDOW};
        const int out_shape[4] = {1, NX_GOV_OUT_DIM, 1, 1};
        int ok = nvn_ane_eval_f16(g_hgov_rt.model, g_hgov_rt.in_stage, in_shape,
                                  g_hgov_rt.out_stage, out_shape);
        if (ok && atomic_load_explicit(&g_hgov_rt.gen, memory_order_acquire) == my_gen) {
            float tmp[NX_GOV_OUT_DIM];
            for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
                float v = hgov_f16_to_f32(g_hgov_rt.out_stage[i]);
                if (v < -1.0f) v = -1.0f;
                if (v > 1.0f) v = 1.0f;
                tmp[i] = v;
            }
            uint32_t s = atomic_load_explicit(&g_hgov_rt.out_seqlock, memory_order_relaxed);
            atomic_store_explicit(&g_hgov_rt.out_seqlock, s + 1u, memory_order_release);
            memcpy(g_hgov_rt.out_y12, tmp, sizeof(tmp));
            atomic_store_explicit(&g_hgov_rt.out_seqlock, s + 2u, memory_order_release);
            atomic_fetch_add_explicit(&g_hgov_rt.out_seq, 1u, memory_order_release);
            atomic_fetch_add_explicit(&g_hgov_rt.eval_count, 1u, memory_order_relaxed);
        }
        atomic_store_explicit(&g_hgov_rt.busy, 0, memory_order_release);
    } });
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!out_y12) return 0;
    uint32_t seq = atomic_load_explicit(&g_hgov_rt.out_seq, memory_order_acquire);
    if (seq == 0u) return 0;
    for (int tries = 0; tries < 4; tries++) {
        uint32_t s0 = atomic_load_explicit(&g_hgov_rt.out_seqlock, memory_order_acquire);
        if (s0 & 1u) continue;
        float tmp[NX_GOV_OUT_DIM];
        memcpy(tmp, g_hgov_rt.out_y12, sizeof(tmp));
        uint32_t s1 = atomic_load_explicit(&g_hgov_rt.out_seqlock, memory_order_acquire);
        if (s0 == s1) {
            memcpy(out_y12, tmp, sizeof(tmp));
            if (out_seq) *out_seq = seq;
            return 1;
        }
    }
    return 0;
}

void nvn_hyper_gov_trim(int level) {
    if (level < 2) return;
    atomic_fetch_add_explicit(&g_hgov_rt.gen, 1u, memory_order_acq_rel);
    if (!g_hgov_rt.q) return;
    void (^drop_block)(void) = ^{ @autoreleasepool {
        if (g_hgov_rt.model && nvn_ane_free) {
            nvn_ane_free(g_hgov_rt.model);
            g_hgov_rt.model = NULL;
        }
        atomic_store_explicit(&g_hgov_rt.failed, 0, memory_order_release);
    } };
    if (dispatch_get_specific(k_hgov_q_key) == k_hgov_q_key) {
        drop_block();
    } else if (level >= 3) {
        dispatch_sync(g_hgov_rt.q, drop_block);
    } else {
        dispatch_async(g_hgov_rt.q, drop_block);
    }
}
