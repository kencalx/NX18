// Dedicated Apple Neural Engine (ANE, 0% GPU) runtime for Wave 54 HyperGovAneNet.
// Executes static FP16 BC1S [1, 16, 1, 32] -> [1, 12, 1, 1] dual-horizon temporal inference asynchronously
// on a QOS_CLASS_USER_INITIATED (upgraded from QOS_CLASS_UTILITY) serial queue via nvn_ane.h (MLComputeUnitsCPUAndNeuralEngine), with an
// exact FP16 C Conv2d mirror for zero-blind-gap evaluation during cold load or background reload.
#import <Foundation/Foundation.h>
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#endif
#include <dispatch/dispatch.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include <time.h>
#ifdef __aarch64__
#include <arm_neon.h>
#endif

#include "../../host/dm_gov.h"
#include "nvn_hyper_gov_pkg.h"

__attribute__((weak, format(printf, 1, 2))) void dm_log(const char *fmt, ...) { (void)fmt; }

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

// Exact scalar FP16-weight mirror of HyperGovAneNet (reference & non-arm64 fallback).
int nvn_hyper_gov_cpu_eval_f16_scalar(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                                      float out_y12[NX_GOV_OUT_DIM]) {
    if (!in_bc1s_f16 || !out_y12) return 0;
    float x0[16][NX_GOV_WINDOW];
    float h1[32][NX_GOV_WINDOW];
    float h2[32][NX_GOV_WINDOW];
    float h3[32][NX_GOV_WINDOW];
    float hp[32];
    float hm[32];

    for (int c = 0; c < 16; c++) {
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            float v = hgov_f16_to_f32(in_bc1s_f16[c * NX_GOV_WINDOW + t]);
            if (v < 0.0f) v = 0.0f;
            if (v > 1.0f) v = 1.0f;
            x0[c][t] = v;
        }
    }

    // c1: Conv2d(16, 32, k=(1,3), pad=(0,1)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c1_b[o]);
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            float acc = b;
            for (int c = 0; c < 16; c++) {
                int wbase = (o * 16 + c) * 3;
                if (t > 0) acc += x0[c][t - 1] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 0]);
                acc += x0[c][t] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 1]);
                if (t + 1 < NX_GOV_WINDOW) acc += x0[c][t + 1] * hgov_f16_to_f32(k_hyper_gov_c1_w[wbase + 2]);
            }
            h1[o][t] = hgov_silu(acc);
        }
    }

    // c2: Conv2d(32, 32, k=(1,3), dil=(1,2), pad=(0,2)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c2_b[o]);
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            float acc = b;
            for (int c = 0; c < 32; c++) {
                int wbase = (o * 32 + c) * 3;
                if (t >= 2) acc += h1[c][t - 2] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 0]);
                acc += h1[c][t] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 1]);
                if (t + 2 < NX_GOV_WINDOW) acc += h1[c][t + 2] * hgov_f16_to_f32(k_hyper_gov_c2_w[wbase + 2]);
            }
            h2[o][t] = hgov_silu(acc);
        }
    }

    // c3: Conv2d(32, 32, k=(1,3), dil=(1,4), pad=(0,4)) + SiLU
    for (int o = 0; o < 32; o++) {
        float b = hgov_f16_to_f32(k_hyper_gov_c3_b[o]);
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            float acc = b;
            for (int c = 0; c < 32; c++) {
                int wbase = (o * 32 + c) * 3;
                if (t >= 4) acc += h2[c][t - 4] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 0]);
                acc += h2[c][t] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 1]);
                if (t + 4 < NX_GOV_WINDOW) acc += h2[c][t + 4] * hgov_f16_to_f32(k_hyper_gov_c3_w[wbase + 2]);
            }
            h3[o][t] = hgov_silu(acc);
        }
    }

    // cpool: Conv2d(32, 32, k=(1,32), groups=32) + SiLU
    for (int o = 0; o < 32; o++) {
        float acc = hgov_f16_to_f32(k_hyper_gov_cpool_b[o]);
        int wbase = o * NX_GOV_WINDOW;
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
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

#ifdef __aarch64__
static inline float32x4_t hgov_silu_f32x4(float32x4_t x) {
    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t vone  = vdupq_n_f32(1.0f);
    const float32x4_t vlo   = vdupq_n_f32(-20.0f);
    const float32x4_t vhi   = vdupq_n_f32(20.0f);

    float32x4_t y = vminq_f32(vmaxq_f32(vnegq_f32(x), vlo), vhi);
    float32x4_t n = vrndnq_f32(vmulq_n_f32(y, 1.4426950408889634f));
    float32x4_t r = vfmsq_n_f32(y, n, 0.693145751953125f);
    r = vfmsq_n_f32(r, n, 1.428606765330187045e-6f);

    float32x4_t p = vdupq_n_f32(1.98412698e-4f);
    p = vfmaq_f32(vdupq_n_f32(1.38888889e-3f), p, r);
    p = vfmaq_f32(vdupq_n_f32(8.33333333e-3f), p, r);
    p = vfmaq_f32(vdupq_n_f32(4.16666667e-2f), p, r);
    p = vfmaq_f32(vdupq_n_f32(1.66666667e-1f), p, r);
    p = vfmaq_f32(vdupq_n_f32(5.0e-1f), p, r);
    p = vfmaq_f32(vone, p, r);
    p = vfmaq_f32(vone, p, r);

    int32x4_t ni = vcvtq_s32_f32(n);
    float32x4_t pow2n = vreinterpretq_f32_s32(vshlq_n_s32(vaddq_s32(ni, vdupq_n_s32(127)), 23));
    float32x4_t exp_neg = vmulq_f32(p, pow2n);
    float32x4_t denom = vaddq_f32(vone, exp_neg);
    float32x4_t res = vdivq_f32(x, denom);
    res = vbslq_f32(vcgtq_f32(x, vhi), x, res);
    res = vbslq_f32(vcltq_f32(x, vlo), vzero, res);
    return res;
}

// NEON AArch64 vectorized mirror of HyperGovAneNet across T=32 (0 B dirty BSS: reads FP16 weights directly from __TEXT,__const).
int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                               float out_y12[NX_GOV_OUT_DIM]) {
    if (!in_bc1s_f16 || !out_y12) return 0;

    enum { NG = NX_GOV_WINDOW / 4 };
    _Static_assert(NX_GOV_WINDOW == 32 && NG == 8, "NEON evaluator expects NX_GOV_WINDOW == 32");

    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t vone  = vdupq_n_f32(1.0f);
    const uint32x4_t abs_mask = vdupq_n_u32(0x7FFFFFFFu);
    const uint32x4_t inf_bits = vdupq_n_u32(0x7F800000u);

    float32x4_t x0[16][NG];
    float32x4_t x0_l[16][NG];
    float32x4_t x0_r[16][NG];
    float32x4_t h1[32][NG];
    float32x4_t h1_sh[32][NG + 1];
    float32x4_t h2[32][NG];
    float32x4_t h3[32][NG];
    float hp[32];
    float hm[32];

    const __fp16 *in_hp = (const __fp16 *)in_bc1s_f16;
    for (int c = 0; c < 16; c++) {
        const __fp16 *row = in_hp + c * NX_GOV_WINDOW;
        for (int g = 0; g < NG; g++) {
            float32x4_t v = vcvt_f32_f16(vld1_f16(row + g * 4));
            uint32x4_t is_fin = vcltq_u32(vandq_u32(vreinterpretq_u32_f32(v), abs_mask), inf_bits);
            v = vbslq_f32(is_fin, v, vzero);
            x0[c][g] = vminq_f32(vmaxq_f32(v, vzero), vone);
        }
        x0_l[c][0] = vextq_f32(vzero, x0[c][0], 3);
        for (int g = 1; g < NG; g++) {
            x0_l[c][g] = vextq_f32(x0[c][g - 1], x0[c][g], 3);
        }
        for (int g = 0; g < NG - 1; g++) {
            x0_r[c][g] = vextq_f32(x0[c][g], x0[c][g + 1], 1);
        }
        x0_r[c][NG - 1] = vextq_f32(x0[c][NG - 1], vzero, 1);
    }

    // c1: Conv2d(16, 32, k=(1,3), pad=(0,1)) + SiLU
    for (int o = 0; o < 32; o++) {
        float32x4_t a[NG];
        float32x4_t vb = vdupq_n_f32(hgov_f16_to_f32(k_hyper_gov_c1_b[o]));
        for (int g = 0; g < NG; g++) a[g] = vb;
        const __fp16 *w = (const __fp16 *)(k_hyper_gov_c1_w + o * 16 * 3);
        for (int c = 0; c < 16; c++, w += 3) {
            float w0 = (float)w[0], w1 = (float)w[1], w2 = (float)w[2];
            for (int g = 0; g < NG; g++) {
                a[g] = vfmaq_n_f32(a[g], x0_l[c][g], w0);
                a[g] = vfmaq_n_f32(a[g], x0[c][g], w1);
                a[g] = vfmaq_n_f32(a[g], x0_r[c][g], w2);
            }
        }
        for (int g = 0; g < NG; g++) h1[o][g] = hgov_silu_f32x4(a[g]);
        h1_sh[o][0] = vextq_f32(vzero, h1[o][0], 2);
        for (int g = 1; g < NG; g++) {
            h1_sh[o][g] = vextq_f32(h1[o][g - 1], h1[o][g], 2);
        }
        h1_sh[o][NG] = vextq_f32(h1[o][NG - 1], vzero, 2);
    }

    // c2: Conv2d(32, 32, k=(1,3), dil=(1,2), pad=(0,2)) + SiLU
    for (int o = 0; o < 32; o++) {
        float32x4_t a[NG];
        float32x4_t vb = vdupq_n_f32(hgov_f16_to_f32(k_hyper_gov_c2_b[o]));
        for (int g = 0; g < NG; g++) a[g] = vb;
        const __fp16 *w = (const __fp16 *)(k_hyper_gov_c2_w + o * 32 * 3);
        for (int c = 0; c < 32; c++, w += 3) {
            float w0 = (float)w[0], w1 = (float)w[1], w2 = (float)w[2];
            for (int g = 0; g < NG; g++) {
                a[g] = vfmaq_n_f32(a[g], h1_sh[c][g], w0);
                a[g] = vfmaq_n_f32(a[g], h1[c][g], w1);
                a[g] = vfmaq_n_f32(a[g], h1_sh[c][g + 1], w2);
            }
        }
        for (int g = 0; g < NG; g++) h2[o][g] = hgov_silu_f32x4(a[g]);
    }

    // c3: Conv2d(32, 32, k=(1,3), dil=(1,4), pad=(0,4)) + SiLU
    for (int o = 0; o < 32; o++) {
        float32x4_t a[NG];
        float32x4_t vb = vdupq_n_f32(hgov_f16_to_f32(k_hyper_gov_c3_b[o]));
        for (int g = 0; g < NG; g++) a[g] = vb;
        const __fp16 *w = (const __fp16 *)(k_hyper_gov_c3_w + o * 32 * 3);
        for (int c = 0; c < 32; c++, w += 3) {
            float w0 = (float)w[0], w1 = (float)w[1], w2 = (float)w[2];
            for (int g = 1; g < NG; g++) a[g] = vfmaq_n_f32(a[g], h2[c][g - 1], w0);
            for (int g = 0; g < NG; g++) a[g] = vfmaq_n_f32(a[g], h2[c][g], w1);
            for (int g = 0; g < NG - 1; g++) a[g] = vfmaq_n_f32(a[g], h2[c][g + 1], w2);
        }
        for (int g = 0; g < NG; g++) h3[o][g] = hgov_silu_f32x4(a[g]);
    }

    // cpool: Conv2d(32, 32, k=(1,32), groups=32) + SiLU
    for (int o = 0; o < 32; o++) {
        const __fp16 *w = (const __fp16 *)(k_hyper_gov_cpool_w + o * NX_GOV_WINDOW);
        float32x4_t acc = vmulq_f32(h3[o][0], vcvt_f32_f16(vld1_f16(w + 0)));
        for (int g = 1; g < NG; g++) {
            acc = vfmaq_f32(acc, h3[o][g], vcvt_f32_f16(vld1_f16(w + g * 4)));
        }
        hp[o] = hgov_silu(hgov_f16_to_f32(k_hyper_gov_cpool_b[o]) + vaddvq_f32(acc));
    }

    // cmix: Conv2d(32, 32, k=(1,1)) + SiLU (4x output-channel tiled, exact FP32 accumulation)
    for (int o = 0; o < 32; o += 4) {
        const __fp16 *w0 = (const __fp16 *)(k_hyper_gov_cmix_w + (o + 0) * 32);
        const __fp16 *w1 = (const __fp16 *)(k_hyper_gov_cmix_w + (o + 1) * 32);
        const __fp16 *w2 = (const __fp16 *)(k_hyper_gov_cmix_w + (o + 2) * 32);
        const __fp16 *w3 = (const __fp16 *)(k_hyper_gov_cmix_w + (o + 3) * 32);
        float32x4_t x = vld1q_f32(hp + 0);
        float32x4_t a0 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w0 + 0)));
        float32x4_t a1 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w1 + 0)));
        float32x4_t a2 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w2 + 0)));
        float32x4_t a3 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w3 + 0)));
        for (int c = 4; c < 32; c += 4) {
            x = vld1q_f32(hp + c);
            a0 = vfmaq_f32(a0, x, vcvt_f32_f16(vld1_f16(w0 + c)));
            a1 = vfmaq_f32(a1, x, vcvt_f32_f16(vld1_f16(w1 + c)));
            a2 = vfmaq_f32(a2, x, vcvt_f32_f16(vld1_f16(w2 + c)));
            a3 = vfmaq_f32(a3, x, vcvt_f32_f16(vld1_f16(w3 + c)));
        }
        float32x4_t sums = vpaddq_f32(vpaddq_f32(a0, a1), vpaddq_f32(a2, a3));
        float32x4_t bias = vcvt_f32_f16(vld1_f16((const __fp16 *)(k_hyper_gov_cmix_b + o)));
        vst1q_f32(hm + o, hgov_silu_f32x4(vaddq_f32(bias, sums)));
    }

    // chead: Conv2d(32, 12, k=(1,1)) + tanh (4x output-channel tiled, exact FP32 accumulation)
    for (int o = 0; o < 12; o += 4) {
        const __fp16 *w0 = (const __fp16 *)(k_hyper_gov_chead_w + (o + 0) * 32);
        const __fp16 *w1 = (const __fp16 *)(k_hyper_gov_chead_w + (o + 1) * 32);
        const __fp16 *w2 = (const __fp16 *)(k_hyper_gov_chead_w + (o + 2) * 32);
        const __fp16 *w3 = (const __fp16 *)(k_hyper_gov_chead_w + (o + 3) * 32);
        float32x4_t x = vld1q_f32(hm + 0);
        float32x4_t a0 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w0 + 0)));
        float32x4_t a1 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w1 + 0)));
        float32x4_t a2 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w2 + 0)));
        float32x4_t a3 = vmulq_f32(x, vcvt_f32_f16(vld1_f16(w3 + 0)));
        for (int c = 4; c < 32; c += 4) {
            x = vld1q_f32(hm + c);
            a0 = vfmaq_f32(a0, x, vcvt_f32_f16(vld1_f16(w0 + c)));
            a1 = vfmaq_f32(a1, x, vcvt_f32_f16(vld1_f16(w1 + c)));
            a2 = vfmaq_f32(a2, x, vcvt_f32_f16(vld1_f16(w2 + c)));
            a3 = vfmaq_f32(a3, x, vcvt_f32_f16(vld1_f16(w3 + c)));
        }
        float32x4_t sums = vpaddq_f32(vpaddq_f32(a0, a1), vpaddq_f32(a2, a3));
        float32x4_t bias = vcvt_f32_f16(vld1_f16((const __fp16 *)(k_hyper_gov_chead_b + o)));
        float pre[4];
        vst1q_f32(pre, vaddq_f32(bias, sums));
        for (int k = 0; k < 4; k++) {
            float v = tanhf(pre[k]);
            if (!isfinite(v)) v = 0.0f;
            if (v < -1.0f) v = -1.0f;
            if (v > 1.0f) v = 1.0f;
            out_y12[o + k] = v;
        }
    }
    return 1;
}
#else
int nvn_hyper_gov_cpu_eval_f16(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                               float out_y12[NX_GOV_OUT_DIM]) {
    return nvn_hyper_gov_cpu_eval_f16_scalar(in_bc1s_f16, out_y12);
}
#endif

enum {
    HGOV_ANE_RAIL_IDLE_NS    = 4800000000ULL, // 4.8 s conservative margin below 5.0 s ANE rail power-gate
    HGOV_ANE_WARM_STREAK_MIN = 2u             // Require 2 consecutive warm completions before same-tick 1.5 ms wait
};

typedef struct hgov_ane_rt {
    // Cache line 0: Producer-written submit/control state
    struct {
        _Alignas(128) dispatch_queue_t q;
        _Atomic int      q_ready;
        _Atomic int      busy;
        _Atomic uint32_t gen;
        _Atomic uint32_t submit_idx;
        _Atomic uint32_t latest_submit_id;
        _Atomic uint32_t last_queued_id;
    } prod;
    // Cache line 1: Worker-written model/output state
    struct {
        _Alignas(128) nvn_ane_model_t *model;
        _Atomic int      failed;
        _Atomic int      model_warm;
        _Atomic int      logged_ready;
        _Atomic uint32_t done_submit_id;
        _Atomic uint32_t out_seqlock; // even = stable, odd = writer active
        _Atomic uint32_t out_seq;
        _Atomic uint64_t eval_count;
        _Atomic uint64_t zc_hits;
        _Atomic uint64_t last_done_ns;
        _Atomic uint32_t warm_streak;
        _Atomic uint32_t out_y12_bits[NX_GOV_OUT_DIM];
    } work;
    // Cache line 2: Same-tick bounded-wait completion condvar
    _Alignas(128) struct {
        pthread_mutex_t  mu;
        pthread_cond_t   cv;
        _Atomic uint32_t waiters;
    } sync;
    // 128 B-aligned double-buffered 32-FP16 (64 B) strided ANE DMA staging (Wave 59)
    // Upgraded from packed uint16_t in_stage[2][256]; / uint16_t out_stage[2][32];
    // to 16 * 32 halfs = 1024 B in, 12 * 32 halfs = 768 B out per slot for 100% zero-copy ANE DMA.
    _Alignas(128) uint16_t in_stage[2][512];
    _Alignas(128) uint16_t out_stage[2][384];
} hgov_ane_rt_t;

_Static_assert(offsetof(hgov_ane_rt_t, sync) - offsetof(hgov_ane_rt_t, work) == 128,
               "work cache line must stay within single 128 B line");
_Static_assert(offsetof(hgov_ane_rt_t, in_stage) - offsetof(hgov_ane_rt_t, sync) == 128,
               "sync cache line must stay within single 128 B line");
_Static_assert(sizeof(((hgov_ane_rt_t *)0)->in_stage[0]) == 1024, "in_stage slot must be 1024 B");
_Static_assert(sizeof(((hgov_ane_rt_t *)0)->out_stage[0]) == 768, "out_stage slot must be 768 B");

static _Alignas(128) hgov_ane_rt_t g_hgov_rt;
static const char *const k_hgov_q_key = "nx18.hypergov.ane";

static inline void hgov_wake_waiters_if_any(void) {
    atomic_thread_fence(memory_order_seq_cst);
    if (atomic_load_explicit(&g_hgov_rt.sync.waiters, memory_order_relaxed) > 0u) {
        pthread_mutex_lock(&g_hgov_rt.sync.mu);
        pthread_cond_broadcast(&g_hgov_rt.sync.cv);
        pthread_mutex_unlock(&g_hgov_rt.sync.mu);
    }
}

static void hgov_ensure_queue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pthread_mutex_init(&g_hgov_rt.sync.mu, NULL);
        pthread_cond_init(&g_hgov_rt.sync.cv, NULL);
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_hgov_rt.prod.q = dispatch_queue_create("nx18.hypergov.ane", attr);
        dispatch_queue_set_specific(g_hgov_rt.prod.q, k_hgov_q_key, (void *)k_hgov_q_key, NULL);
#if TARGET_OS_IPHONE
        [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidEnterBackgroundNotification
                        object:nil
                         queue:nil
                    usingBlock:^(__unused NSNotification *note) {
                        nvn_hyper_gov_trim(3);
                    }];
#endif
        atomic_store_explicit(&g_hgov_rt.prod.q_ready, 1, memory_order_release);
    });
}

static inline uint16_t hgov_sanitize_f16_01(uint16_t bits) {
    if ((bits & 0x7C00u) == 0x7C00u) return 0x0000u; // NaN or Inf -> 0.0
    if ((bits & 0x8000u) != 0u) return 0x0000u;      // negative -> 0.0
    if (bits > 0x3C00u) return 0x3C00u;              // > 1.0 -> 1.0
    return bits;
}

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    if (!in_bc1s_f16) return 0;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc ||
        (!nvn_ane_eval_f16_strided && !nvn_ane_eval_f16_aligned && !nvn_ane_eval_f16) || !nvn_ane_available()) {
        // ANE is offline/throttled: invalidate any previously completed done_submit_id so stale ticks are never read.
        atomic_store_explicit(&g_hgov_rt.work.done_submit_id, 0u, memory_order_release);
        return 0;
    }
    if (atomic_load_explicit(&g_hgov_rt.work.failed, memory_order_relaxed)) {
        atomic_store_explicit(&g_hgov_rt.work.done_submit_id, 0u, memory_order_release);
        return 0;
    }
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(
            &g_hgov_rt.prod.busy, &expected, 1, memory_order_acq_rel, memory_order_relaxed))
        return 0;
    uint32_t sub_id = atomic_fetch_add_explicit(&g_hgov_rt.prod.latest_submit_id, 1u, memory_order_acq_rel) + 1u;

    hgov_ensure_queue();
    atomic_store_explicit(&g_hgov_rt.prod.last_queued_id, sub_id, memory_order_release);
    uint32_t slot = atomic_fetch_add_explicit(&g_hgov_rt.prod.submit_idx, 1u, memory_order_relaxed) & 1u;
    uint16_t *dst_stage = g_hgov_rt.in_stage[slot];
    for (int c = 0; c < NX_GOV_CHANNELS; c++) {
        const uint16_t *src_row = in_bc1s_f16 + c * NX_GOV_WINDOW;
        uint16_t *dst_row = dst_stage + c * 32;
        for (int t = 0; t < NX_GOV_WINDOW; t++) {
            dst_row[t] = hgov_sanitize_f16_01(src_row[t]);
        }
#if NX_GOV_WINDOW < 32
        memset(dst_row + NX_GOV_WINDOW, 0, (32 - NX_GOV_WINDOW) * sizeof(uint16_t));
#endif
    }
    uint32_t my_gen = atomic_load_explicit(&g_hgov_rt.prod.gen, memory_order_acquire);

    dispatch_async(g_hgov_rt.prod.q, ^{ @autoreleasepool {
        if (atomic_load_explicit(&g_hgov_rt.prod.gen, memory_order_acquire) != my_gen) {
            atomic_store_explicit(&g_hgov_rt.prod.busy, 0, memory_order_release);
            hgov_wake_waiters_if_any();
            return;
        }
        if (!g_hgov_rt.work.model) {
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            g_hgov_rt.work.model = nvn_ane_load_mlmodelc(
                "hyper_gov",
                HYPER_GOV_ANE_PKG_HASH,
                k_hyper_gov_ane_files,
                HYPER_GOV_ANE_PKG_FILE_COUNT);
            if (!g_hgov_rt.work.model) {
                // Only latch permanent failure when ANE is still reported available; transient Critical thermal
                // unavailability during load must recover automatically once the device cools.
                if (!nvn_ane_available || nvn_ane_available()) {
                    atomic_store_explicit(&g_hgov_rt.work.failed, 1, memory_order_release);
                }
                atomic_store_explicit(&g_hgov_rt.prod.busy, 0, memory_order_release);
                hgov_wake_waiters_if_any();
                return;
            }
            if (!atomic_exchange_explicit(&g_hgov_rt.work.logged_ready, 1, memory_order_relaxed)) {
                double ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1e6;
                if (dm_log) dm_log("[dm] [nvn-mtl] bowser: HyperGovAneNet ready on dedicated ANE (%.1f ms)", ms);
            }
        }
        atomic_store_explicit(&g_hgov_rt.work.model_warm, 1, memory_order_release);
        uint16_t *in_buf = g_hgov_rt.in_stage[slot];
        uint16_t *out_buf = g_hgov_rt.out_stage[slot];
        int ok = 0;
        int was_zc = 0;
        int strided_used = 0;
        _Alignas(64) uint16_t out_pack[32] = {0};
        if (nvn_ane_eval_f16_strided) {
            const uint32_t in_shape[4] = {1u, (uint32_t)NX_GOV_CHANNELS, 1u, (uint32_t)NX_GOV_WINDOW};
            const uint32_t out_shape[4] = {1u, (uint32_t)NX_GOV_OUT_DIM, 1u, 1u};
            ok = nvn_ane_eval_f16_strided(g_hgov_rt.work.model, in_buf, in_shape, 32u,
                                          out_buf, out_shape, 32u, sizeof(g_hgov_rt.out_stage[0]), &was_zc);
            strided_used = 1;
        } else {
            const int in_shape[4] = {1, NX_GOV_CHANNELS, 1, NX_GOV_WINDOW};
            const int out_shape[4] = {1, NX_GOV_OUT_DIM, 1, 1};
            _Alignas(64) uint16_t in_pack[NX_GOV_CHANNELS * NX_GOV_WINDOW];
            for (int c = 0; c < NX_GOV_CHANNELS; c++) {
                memcpy(in_pack + c * NX_GOV_WINDOW, in_buf + c * 32, NX_GOV_WINDOW * sizeof(uint16_t));
            }
            if (nvn_ane_eval_f16_aligned) {
                ok = nvn_ane_eval_f16_aligned(g_hgov_rt.work.model, in_pack, in_shape,
                                              out_pack, out_shape, sizeof(out_pack));
            } else if (nvn_ane_eval_f16) {
                ok = nvn_ane_eval_f16(g_hgov_rt.work.model, in_pack, in_shape, out_pack, out_shape);
            }
        }
        int ok_pub = 0;
        if (ok && was_zc) {
            atomic_fetch_add_explicit(&g_hgov_rt.work.zc_hits, 1u, memory_order_relaxed);
        }
        if (ok && atomic_load_explicit(&g_hgov_rt.prod.gen, memory_order_acquire) == my_gen) {
            float tmp[NX_GOV_OUT_DIM];
            int all_fin = 1;
            for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
                uint16_t raw_h = strided_used ? out_buf[i * 32] : out_pack[i];
                if ((raw_h & 0x7C00u) == 0x7C00u) {
                    all_fin = 0;
                    break;
                }
                float v = hgov_f16_to_f32(raw_h);
                if (!isfinite(v)) {
                    all_fin = 0;
                    break;
                }
                if (v < -1.0f) v = -1.0f;
                if (v > 1.0f) v = 1.0f;
                tmp[i] = v;
            }
            if (all_fin) {
                uint32_t s = atomic_load_explicit(&g_hgov_rt.work.out_seqlock, memory_order_relaxed);
                atomic_store_explicit(&g_hgov_rt.work.out_seqlock, s + 1u, memory_order_relaxed);
                atomic_thread_fence(memory_order_acq_rel);
                for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
                    uint32_t bits = 0u;
                    memcpy(&bits, &tmp[i], sizeof(bits));
                    atomic_store_explicit(&g_hgov_rt.work.out_y12_bits[i], bits, memory_order_relaxed);
                }
                atomic_fetch_add_explicit(&g_hgov_rt.work.out_seq, 1u, memory_order_relaxed);
                atomic_store_explicit(&g_hgov_rt.work.out_seqlock, s + 2u, memory_order_release);
                atomic_fetch_add_explicit(&g_hgov_rt.work.eval_count, 1u, memory_order_relaxed);
                uint64_t done_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                uint64_t prev_ns = atomic_load_explicit(&g_hgov_rt.work.last_done_ns, memory_order_relaxed);
                uint32_t prev_st = atomic_load_explicit(&g_hgov_rt.work.warm_streak, memory_order_relaxed);
                uint32_t next_st = (prev_ns == 0ULL || done_ns < prev_ns || (done_ns - prev_ns) > HGOV_ANE_RAIL_IDLE_NS)
                                   ? 1u
                                   : (prev_st < 8u ? (prev_st + 1u) : 8u);
                atomic_store_explicit(&g_hgov_rt.work.warm_streak, next_st, memory_order_relaxed);
                atomic_store_explicit(&g_hgov_rt.work.last_done_ns, done_ns, memory_order_release);
                ok_pub = 1;
            }
        }
        if (ok_pub) {
            atomic_store_explicit(&g_hgov_rt.work.done_submit_id, sub_id, memory_order_release);
        }
        atomic_store_explicit(&g_hgov_rt.prod.busy, 0, memory_order_release);
        hgov_wake_waiters_if_any();
    } });
    return 1;
}

static int hgov_ane_read_ready(uint32_t want_id, float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (atomic_load_explicit(&g_hgov_rt.work.done_submit_id, memory_order_acquire) != want_id) {
        return 0;
    }
    for (int tries = 0; tries < 4; tries++) {
        uint32_t s0 = atomic_load_explicit(&g_hgov_rt.work.out_seqlock, memory_order_acquire);
        if (s0 & 1u) continue;
        uint32_t seq = atomic_load_explicit(&g_hgov_rt.work.out_seq, memory_order_relaxed);
        if (seq == 0u) return 0;
        float tmp[NX_GOV_OUT_DIM];
        for (int i = 0; i < NX_GOV_OUT_DIM; i++) {
            uint32_t bits = atomic_load_explicit(&g_hgov_rt.work.out_y12_bits[i], memory_order_relaxed);
            memcpy(&tmp[i], &bits, sizeof(bits));
        }
        atomic_thread_fence(memory_order_acquire);
        uint32_t s1 = atomic_load_explicit(&g_hgov_rt.work.out_seqlock, memory_order_relaxed);
        if (s0 == s1) {
            memcpy(out_y12, tmp, sizeof(tmp));
            if (out_seq) *out_seq = seq;
            return 1;
        }
    }
    return 0;
}

int nvn_hyper_gov_ane_poll_nowait(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!out_y12) return 0;
    uint32_t want_id = atomic_load_explicit(&g_hgov_rt.prod.latest_submit_id, memory_order_acquire);
    uint32_t queued_id = atomic_load_explicit(&g_hgov_rt.prod.last_queued_id, memory_order_acquire);
    if (want_id == 0u || queued_id != want_id) {
        return 0;
    }
    return hgov_ane_read_ready(want_id, out_y12, out_seq);
}

static inline int hgov_ane_rail_is_warm_at(uint64_t now_ns) {
    if (atomic_load_explicit(&g_hgov_rt.work.model_warm, memory_order_acquire) == 0) return 0;
    uint64_t last_ns = atomic_load_explicit(&g_hgov_rt.work.last_done_ns, memory_order_acquire);
    uint32_t streak  = atomic_load_explicit(&g_hgov_rt.work.warm_streak, memory_order_relaxed);
    if (last_ns == 0ULL || streak < HGOV_ANE_WARM_STREAK_MIN) return 0;
    if (now_ns < last_ns || (now_ns - last_ns) > HGOV_ANE_RAIL_IDLE_NS) return 0;
    return 1;
}

int nvn_hyper_gov_ane_is_rail_warm(void) {
    return hgov_ane_rail_is_warm_at(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

void nvn_hyper_gov_ane_backdate_idle_for_test(uint64_t delta_ns) {
    uint64_t cur = atomic_load_explicit(&g_hgov_rt.work.last_done_ns, memory_order_relaxed);
    uint64_t nxt = (cur > delta_ns + 1ULL) ? (cur - delta_ns) : 1ULL;
    atomic_store_explicit(&g_hgov_rt.work.last_done_ns, nxt, memory_order_release);
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!out_y12) return 0;
    uint32_t want_id = atomic_load_explicit(&g_hgov_rt.prod.latest_submit_id, memory_order_acquire);
    uint32_t queued_id = atomic_load_explicit(&g_hgov_rt.prod.last_queued_id, memory_order_acquire);
    if (want_id == 0u || queued_id != want_id) {
        return 0;
    }
    if (atomic_load_explicit(&g_hgov_rt.work.done_submit_id, memory_order_acquire) != want_id &&
        atomic_load_explicit(&g_hgov_rt.prod.busy, memory_order_acquire) != 0 &&
        hgov_ane_rail_is_warm_at(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))) {
        pthread_mutex_lock(&g_hgov_rt.sync.mu);
        atomic_fetch_add_explicit(&g_hgov_rt.sync.waiters, 1u, memory_order_seq_cst);
        if (atomic_load_explicit(&g_hgov_rt.work.done_submit_id, memory_order_acquire) != want_id &&
            atomic_load_explicit(&g_hgov_rt.prod.busy, memory_order_acquire) != 0) {
            struct timespec rel = {0, 1500000};
            (void)pthread_cond_timedwait_relative_np(&g_hgov_rt.sync.cv, &g_hgov_rt.sync.mu, &rel);
        }
        atomic_fetch_sub_explicit(&g_hgov_rt.sync.waiters, 1u, memory_order_release);
        pthread_mutex_unlock(&g_hgov_rt.sync.mu);
    }
    return hgov_ane_read_ready(want_id, out_y12, out_seq);
}

uint64_t nvn_hyper_gov_ane_zc_hits(void) {
    return atomic_load_explicit(&g_hgov_rt.work.zc_hits, memory_order_relaxed);
}

void nvn_hyper_gov_trim(int level) {
    // Active workloads keep HyperGovAneNet resident (prior guard: if (level < 2 || level > 4) return;);
    // Phase 8 permits level == 6 unload ONLY when Bowser is cold-sleeping under critical Tier-2 pressure.
    int cold_crit = (level == 6 && dm_gov_is_cold_sleeping());
    if ((level < 2 || level > 4) && !cold_crit) return;
    atomic_fetch_add_explicit(&g_hgov_rt.prod.gen, 1u, memory_order_acq_rel);
    atomic_store_explicit(&g_hgov_rt.work.model_warm, 0, memory_order_release);
    atomic_store_explicit(&g_hgov_rt.work.warm_streak, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_hgov_rt.work.last_done_ns, 0ULL, memory_order_release);
    if (!atomic_load_explicit(&g_hgov_rt.prod.q_ready, memory_order_acquire)) return;
    if (!g_hgov_rt.prod.q) return;
    void (^drop_block)(void) = ^{ @autoreleasepool {
        nvn_ane_model_t *was_model = g_hgov_rt.work.model;
        if (was_model && nvn_ane_free) {
            nvn_ane_free(was_model);
            g_hgov_rt.work.model = NULL;
        }
        atomic_store_explicit(&g_hgov_rt.work.model_warm, 0, memory_order_release);
        atomic_store_explicit(&g_hgov_rt.work.warm_streak, 0u, memory_order_relaxed);
        atomic_store_explicit(&g_hgov_rt.work.last_done_ns, 0ULL, memory_order_release);
        atomic_store_explicit(&g_hgov_rt.work.failed, 0, memory_order_release);
        if ((level == 3 || cold_crit) && was_model != NULL) {
            if (dm_log) dm_log("[dm] [nvn-mtl] bowser: HyperGovAneNet unloaded on background trim (will reload from cache on demand)");
        }
    } };
    if (dispatch_get_specific(k_hgov_q_key) == k_hgov_q_key) {
        drop_block();
    } else {
        dispatch_async(g_hgov_rt.prod.q, drop_block);
    }
}
