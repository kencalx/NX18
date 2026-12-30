#!/usr/bin/env python3
# pyright: reportMissingImports=false
from __future__ import annotations

import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BUILDER = ROOT / "dm/gfx/tools/build_hyper_gov_coreai.py"
PKG_H = ROOT / "dm/gfx/nvn/nvn_hyper_gov_pkg.h"
GOV_M = ROOT / "dm/gfx/nvn/nvn_hyper_gov.m"
ANE_M = ROOT / "dm/gfx/nvn/nvn_ane.m"
HOST_DIR = ROOT / "dm/host"
NVN_DIR = ROOT / "dm/gfx/nvn"
THIS_TEST = Path(__file__).resolve()

HARNESS_M = r"""
#import <Foundation/Foundation.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "dm_gov.h"

typedef CFDictionaryRef (*ior_copy_all_fn)(int a, int b);
typedef CFTypeRef (*ior_create_sub_fn)(void *a, CFMutableDictionaryRef b, CFMutableDictionaryRef *c, uint64_t d, CFTypeRef e);
typedef CFDictionaryRef (*ior_create_samples_fn)(CFTypeRef sub, CFMutableDictionaryRef chs, CFTypeRef *err);
typedef CFDictionaryRef (*ior_create_delta_fn)(CFDictionaryRef a, CFDictionaryRef b, CFTypeRef *err);
typedef void (*ior_iterate_fn)(CFDictionaryRef samples, int (^block)(CFDictionaryRef ch));
typedef CFStringRef (*ior_str_fn)(CFDictionaryRef ch);
typedef int (*ior_fmt_fn)(CFDictionaryRef ch);
typedef int64_t (*ior_simple_fn)(CFDictionaryRef ch, int idx);
typedef int (*ior_state_cnt_fn)(CFDictionaryRef ch);
typedef CFStringRef (*ior_state_name_fn)(CFDictionaryRef ch, int idx);
typedef int64_t (*ior_state_res_fn)(CFDictionaryRef ch, int idx);

typedef struct {
    void *dl;
    ior_copy_all_fn copy_all;
    ior_create_sub_fn create_sub;
    ior_create_samples_fn create_samples;
    ior_create_delta_fn create_delta;
    ior_iterate_fn iterate;
    ior_str_fn get_group;
    ior_str_fn get_subgroup;
    ior_str_fn get_name;
    ior_fmt_fn get_fmt;
    ior_simple_fn get_simple;
    ior_state_cnt_fn get_state_cnt;
    ior_state_name_fn get_state_name;
    ior_state_res_fn get_state_res;
    CFTypeRef sub;
    CFMutableDictionaryRef sub_chs;
} ior_ctx_t;

static int ior_init(ior_ctx_t *ctx) {
    memset(ctx, 0, sizeof(*ctx));
    ctx->dl = dlopen("/usr/lib/libIOReport.dylib", RTLD_LAZY | RTLD_LOCAL);
    if (!ctx->dl) return 0;
    ctx->copy_all       = (ior_copy_all_fn)dlsym(ctx->dl, "IOReportCopyAllChannels");
    ctx->create_sub     = (ior_create_sub_fn)dlsym(ctx->dl, "IOReportCreateSubscription");
    ctx->create_samples = (ior_create_samples_fn)dlsym(ctx->dl, "IOReportCreateSamples");
    ctx->create_delta   = (ior_create_delta_fn)dlsym(ctx->dl, "IOReportCreateSamplesDelta");
    ctx->iterate        = (ior_iterate_fn)dlsym(ctx->dl, "IOReportIterate");
    ctx->get_group      = (ior_str_fn)dlsym(ctx->dl, "IOReportChannelGetGroup");
    ctx->get_subgroup   = (ior_str_fn)dlsym(ctx->dl, "IOReportChannelGetSubGroup");
    ctx->get_name       = (ior_str_fn)dlsym(ctx->dl, "IOReportChannelGetChannelName");
    ctx->get_fmt        = (ior_fmt_fn)dlsym(ctx->dl, "IOReportChannelGetFormat");
    ctx->get_simple     = (ior_simple_fn)dlsym(ctx->dl, "IOReportSimpleGetIntegerValue");
    ctx->get_state_cnt  = (ior_state_cnt_fn)dlsym(ctx->dl, "IOReportStateGetCount");
    ctx->get_state_name = (ior_state_name_fn)dlsym(ctx->dl, "IOReportStateGetNameForIndex");
    ctx->get_state_res  = (ior_state_res_fn)dlsym(ctx->dl, "IOReportStateGetResidency");
    if (!ctx->copy_all || !ctx->create_sub || !ctx->create_samples || !ctx->create_delta ||
        !ctx->iterate || !ctx->get_name || !ctx->get_fmt || !ctx->get_state_cnt ||
        !ctx->get_state_name || !ctx->get_state_res) {
        dlclose(ctx->dl);
        ctx->dl = NULL;
        return 0;
    }
    CFDictionaryRef all = ctx->copy_all(0, 0);
    if (!all) return 0;
    CFMutableDictionaryRef mut = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, all);
    CFRelease(all);
    if (!mut) return 0;
    ctx->sub = ctx->create_sub(NULL, mut, &ctx->sub_chs, 0, NULL);
    CFRelease(mut);
    return (ctx->sub && ctx->sub_chs) ? 1 : 0;
}

static void ior_scan_ane_delta(ior_ctx_t *ctx, CFDictionaryRef delta, int *out_ch_seen, uint64_t *out_hw_ticks) {
    __block int seen = 0;
    __block uint64_t ticks = 0;
    if (!ctx->sub || !delta) {
        if (out_ch_seen) *out_ch_seen = 0;
        if (out_hw_ticks) *out_hw_ticks = 0;
        return;
    }
    ctx->iterate(delta, ^int(CFDictionaryRef ch) {
        CFStringRef grp = ctx->get_group ? ctx->get_group(ch) : NULL;
        CFStringRef sgrp = ctx->get_subgroup ? ctx->get_subgroup(ch) : NULL;
        CFStringRef nm = ctx->get_name(ch);
        NSString *nsg = grp ? (__bridge NSString *)grp : @"";
        NSString *nss = sgrp ? (__bridge NSString *)sgrp : @"";
        NSString *nsn = nm ? (__bridge NSString *)nm : @"";
        BOOL is_ane = ([nsn rangeOfString:@"ANE" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                      ([nss rangeOfString:@"ANE" options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                      ([nsg rangeOfString:@"ANE" options:NSCaseInsensitiveSearch].location != NSNotFound);
        if (!is_ane) return 0;
        seen++;
        int fmt = ctx->get_fmt(ch);
        if (fmt == 1 && ctx->get_simple) {
            int64_t v = ctx->get_simple(ch, 0);
            if (v > 0 && v < (1LL << 50)) ticks += (uint64_t)v;
        } else if (fmt == 2) {
            int sc = ctx->get_state_cnt(ch);
            for (int i = 0; i < sc; i++) {
                CFStringRef sn = ctx->get_state_name(ch, i);
                NSString *nssn = sn ? (__bridge NSString *)sn : @"";
                int64_t res = ctx->get_state_res(ch, i);
                if (res <= 0) continue;
                BOOL active_state =
                    ([nssn isEqualToString:@"ACT"] || [nssn isEqualToString:@"ON"] ||
                     [nsn rangeOfString:@"SOC-NI" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                     [nss rangeOfString:@"BW" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                     [nss rangeOfString:@"Fast-Die" options:NSCaseInsensitiveSearch].location != NSNotFound);
                if (active_state && [nssn rangeOfString:@"INACT" options:NSCaseInsensitiveSearch].location == NSNotFound) {
                    ticks += (uint64_t)res;
                }
            }
        }
        return 0;
    });
    if (out_ch_seen) *out_ch_seen = seen;
    if (out_hw_ticks) *out_hw_ticks = ticks;
}

static uint16_t f32_to_f16(float f) {
    _Float16 h = (_Float16)f;
    uint16_t bits = 0;
    memcpy(&bits, &h, sizeof(bits));
    return bits;
}

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static int g_pass = 0, g_fail = 0;
#define CHK(cond, fmt, ...) do { \
    if (cond) { g_pass++; } \
    else { g_fail++; fprintf(stderr, "FAIL line %d: " fmt "\n", __LINE__, ##__VA_ARGS__); } \
} while (0)

int main(void) {
    @autoreleasepool {
        CHK(nvn_hyper_gov_pkg_hash32() != 0u, "pkg hash nonzero");

        // 1. Build 4 synthetic dual-horizon [slow 0..15 | fast 16..31] regime inputs: cool, pre-droop thermal, CPU burst, memory leak
        uint16_t regimes[4][NX_GOV_CHANNELS * NX_GOV_WINDOW];
        memset(regimes, 0, sizeof(regimes));
        for (int r = 0; r < 4; r++) {
            for (int t = 0; t < NX_GOV_WINDOW; t++) {
                float frac = (float)t / (float)(NX_GOV_WINDOW - 1);
                int is_fast = (t >= NX_GOV_SLOW_WIN);
                float ch[16] = {
                    0.40f, 0.02f, 0.95f, 0.02f, 0.25f, 0.00f, 0.833f, 0.78f,
                    0.00f, 0.00f, 0.00f, 0.05f, 0.50f, 0.00f, 0.95f, 0.00f
                };
                if (r == 1) { // pre-droop thermal ramp
                    ch[0] = 0.75f + 0.12f * frac;
                    ch[1] = 0.10f + 0.25f * frac;
                    ch[2] = 0.92f - 0.26f * frac;
                    ch[4] = 0.62f + 0.22f * frac;
                    ch[5] = frac > 0.7f ? 0.33f : 0.0f;
                    ch[7] = 0.52f - 0.12f * frac;
                } else if (r == 2) { // cool CPU-bound burst (cool 32 s slow baseline, fast 4 s burst)
                    ch[0] = 0.45f;
                    ch[2] = 0.94f;
                    ch[3] = is_fast ? 0.28f : 0.08f;
                    ch[6] = 0.78f;
                    ch[7] = 0.42f;
                    ch[8] = is_fast ? 0.75f : 0.00f;
                    ch[10] = is_fast ? 0.30f : 0.00f;
                } else if (r == 3) { // memory leak + 120Hz GPU saturation
                    ch[0] = 0.90f;
                    ch[7] = 0.28f;
                    ch[11] = 0.65f + 0.20f * frac;
                    ch[12] = 0.85f;
                    ch[13] = 0.55f;
                    ch[15] = 0.50f;
                }
                for (int c = 0; c < 16; c++) {
                    regimes[r][c * NX_GOV_WINDOW + t] = f32_to_f16(ch[c]);
                }
            }
        }

        // 2. C FP16 mirror sanity & latency
        float c_out[4][12];
        uint64_t ct0 = now_ns();
        for (int it = 0; it < 200; it++) {
            int ok = nvn_hyper_gov_cpu_eval_f16(regimes[it & 3], c_out[it & 3]);
            CHK(ok == 1, "cpu eval ok");
        }
        double c_us = (double)(now_ns() - ct0) / (200.0 * 1000.0);
        for (int r = 0; r < 4; r++) {
            for (int i = 0; i < 12; i++) {
                CHK(isfinite(c_out[r][i]) && c_out[r][i] >= -1.0f && c_out[r][i] <= 1.0f,
                    "c_out finite bounded r=%d i=%d v=%f", r, i, c_out[r][i]);
            }
        }
        // Directional physics checks on trained weights
        CHK(c_out[1][8] < -0.10f, "pre-droop thermal proposes DRS cut (got %.3f)", c_out[1][8]);
        CHK(c_out[2][9] > 0.05f, "cool CPU burst proposes RT boost (got %.3f)", c_out[2][9]);
        CHK(c_out[3][11] > 0.20f, "mem/GPU pressure proposes ANE offload+trim (got %.3f)", c_out[3][11]);

        // 3. Extreme outlier / NaN / zero-input safety sweep
        uint16_t bad_in[NX_GOV_CHANNELS * NX_GOV_WINDOW];
        for (int i = 0; i < NX_GOV_CHANNELS * NX_GOV_WINDOW; i++) {
            bad_in[i] = (i % 3 == 0) ? 0x7e00u : (i % 3 == 1 ? 0x7c00u : 0x0000u);
        }
        float bad_out[12];
        CHK(nvn_hyper_gov_cpu_eval_f16(bad_in, bad_out) == 1, "bad_in eval ok");
        for (int i = 0; i < 12; i++) {
            CHK(isfinite(bad_out[i]) && bad_out[i] >= -1.0f && bad_out[i] <= 1.0f,
                "bad_out bounded i=%d v=%f", i, bad_out[i]);
        }

        // 4. Dedicated CoreML ANE async submit, poll, PSNR parity vs C mirror, and trim/reload cycle
        double sum_sq = 0.0;
        int n_cmp = 0;
        uint32_t last_seq = 0;
        double ane_ms_acc = 0.0;
        int ane_runs = 0;
        for (int r = 0; r < 4; r++) {
            uint64_t t0 = now_ns();
            int sub = nvn_hyper_gov_ane_submit(regimes[r]);
            CHK(sub == 1, "ane submit r=%d", r);
            float a_out[12] = {0};
            uint32_t seq = 0;
            int got = 0;
            for (int w = 0; w < 2000; w++) {
                if (nvn_hyper_gov_ane_poll(a_out, &seq) && seq > last_seq) {
                    got = 1;
                    last_seq = seq;
                    break;
                }
                struct timespec ts = {0, 1000000};
                nanosleep(&ts, NULL);
            }
            double dt_ms = (double)(now_ns() - t0) / 1e6;
            CHK(got == 1, "ane poll completed r=%d", r);
            if (got) {
                if (r > 0) { ane_ms_acc += dt_ms; ane_runs++; }
                for (int i = 0; i < 12; i++) {
                    CHK(isfinite(a_out[i]) && a_out[i] >= -1.0f && a_out[i] <= 1.0f,
                        "ane out bounded r=%d i=%d v=%f", r, i, a_out[i]);
                    double d = (double)a_out[i] - (double)c_out[r][i];
                    sum_sq += d * d;
                    n_cmp++;
                }
            }
        }
        double mse = n_cmp > 0 ? sum_sq / (double)n_cmp : 1.0;
        double psnr = mse <= 1e-12 ? 99.0 : 10.0 * log10(4.0 / mse);
        double avg_ane_ms = ane_runs > 0 ? ane_ms_acc / (double)ane_runs : 999.0;
        CHK(psnr >= 50.0, "ANE vs C FP16 PSNR >= 50 dB (got %.2f dB)", psnr);
        CHK(nvn_hyper_gov_ane_is_rail_warm() == 1, "rail is warm after consecutive ANE evals");

        // 4b. Unprivileged libIOReport.dylib physical ANE activity check across 16 evaluations
        ior_ctx_t ior;
        int ior_ok = ior_init(&ior);
        int ane_ch_seen = 0;
        uint64_t ane_hw_ticks = 0;
        CFDictionaryRef s1 = ior_ok ? ior.create_samples(ior.sub, ior.sub_chs, NULL) : NULL;
        for (int b = 0; b < 16; b++) {
            CHK(nvn_hyper_gov_ane_submit(regimes[b & 3]) == 1, "ior burst submit b=%d", b);
            float b_out[12] = {0};
            uint32_t b_seq = 0;
            int bgot = 0;
            for (int w = 0; w < 2000; w++) {
                if (nvn_hyper_gov_ane_poll(b_out, &b_seq) && b_seq > last_seq) {
                    bgot = 1;
                    last_seq = b_seq;
                    break;
                }
                struct timespec ts = {0, 1000000};
                nanosleep(&ts, NULL);
            }
            CHK(bgot == 1, "ior burst poll b=%d", b);
        }
        CFDictionaryRef s2 = ior_ok ? ior.create_samples(ior.sub, ior.sub_chs, NULL) : NULL;
        if (s1 && s2) {
            CFDictionaryRef delta = ior.create_delta(s1, s2, NULL);
            if (delta) {
                ior_scan_ane_delta(&ior, delta, &ane_ch_seen, &ane_hw_ticks);
                CFRelease(delta);
            }
        }
        if (s1) CFRelease(s1);
        if (s2) CFRelease(s2);
        if (ior.sub) CFRelease(ior.sub);
        if (ior.sub_chs) CFRelease(ior.sub_chs);
        if (ior.dl) dlclose(ior.dl);
        if (ane_ch_seen > 0) {
            CHK(ane_hw_ticks > 0ULL, "IOReport ANE hardware ticks > 0 (seen=%d ticks=%llu)",
                ane_ch_seen, (unsigned long long)ane_hw_ticks);
        }

        // 4c. >5 s ANE power-rail-off zero-stall fallback (skip 1.5 ms timedwait when cold)
        nvn_hyper_gov_ane_backdate_idle_for_test(5000000000ULL);
        CHK(nvn_hyper_gov_ane_is_rail_warm() == 0, "rail marked cold after 5.0 s idle");
        CHK(nvn_hyper_gov_ane_submit(regimes[2]) == 1, "cold-rail submit ok");
        float cold_out[12] = {0};
        uint32_t cold_seq = 0;
        uint64_t cold_t0 = now_ns();
        int cold_got = nvn_hyper_gov_ane_poll(cold_out, &cold_seq);
        double cold_poll_ms = (double)(now_ns() - cold_t0) / 1e6;
        if (!cold_got) {
            CHK(cold_poll_ms < 0.50, "cold-rail poll skipped 1.5ms wait (got %.3f ms)", cold_poll_ms);
        }
        for (int w = 0; w < 2000 && (!cold_got || cold_seq <= last_seq); w++) {
            cold_got = nvn_hyper_gov_ane_poll(cold_out, &cold_seq);
            if (cold_got && cold_seq > last_seq) break;
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        CHK(cold_got == 1 && cold_seq > last_seq, "cold-rail eval completed");
        if (cold_got && cold_seq > last_seq) last_seq = cold_seq;
        // One more warm eval brings warm_streak back to 2 -> rail warm again
        CHK(nvn_hyper_gov_ane_submit(regimes[0]) == 1, "rewarm submit ok");
        int rwgot = 0;
        for (int w = 0; w < 2000; w++) {
            if (nvn_hyper_gov_ane_poll(cold_out, &cold_seq) && cold_seq > last_seq) {
                rwgot = 1;
                last_seq = cold_seq;
                break;
            }
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        CHK(rwgot == 1, "rewarm eval completed");
        CHK(nvn_hyper_gov_ane_is_rail_warm() == 1, "rail warm again after 2nd post-wake eval");

        // 5. Background unload (level=3) + fast reload cycle
        nvn_hyper_gov_trim(3);
        uint64_t rt0 = now_ns();
        CHK(nvn_hyper_gov_ane_submit(regimes[1]) == 1, "reload submit after trim(3)");
        float r_out[12] = {0};
        uint32_t r_seq = 0;
        int rgot = 0;
        for (int w = 0; w < 2000; w++) {
            if (nvn_hyper_gov_ane_poll(r_out, &r_seq) && r_seq > last_seq) { rgot = 1; break; }
            struct timespec ts = {0, 1000000};
            nanosleep(&ts, NULL);
        }
        double reload_ms = (double)(now_ns() - rt0) / 1e6;
        CHK(rgot == 1, "reload poll ok after trim(3)");
        nvn_hyper_gov_trim(3);

        printf("W54-2 ANE HyperGovAneNet: c_mirror=%.2f us | ane_async_avg=%.2f ms | cold_poll=%.3f ms | reload=%.2f ms | psnr=%.2f dB | ior_ane=%dch/%llu | u_pred=[%.2f,%.2f,%.2f] (%d passed, %d failed)\n",
               c_us, avg_ane_ms, cold_poll_ms, reload_ms, psnr, ane_ch_seen, (unsigned long long)ane_hw_ticks, c_out[1][8], c_out[2][9], c_out[3][11], g_pass, g_fail);
        return g_fail ? 1 : 0;
    }
}
"""


class TestW54HyperGovCoreAiAneStatic(unittest.TestCase):
    def test_pure_lf_and_zero_dm_switches(self) -> None:
        for p in (BUILDER, PKG_H, GOV_M, THIS_TEST):
            self.assertTrue(p.exists(), f"missing {p}")
            data = p.read_bytes()
            self.assertEqual(data.count(b"\r"), 0, f"CR found in {p}")
        for p in (BUILDER, PKG_H, GOV_M):
            txt = p.read_text(encoding="utf-8")
            dm_hits = re.findall(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']', txt)
            self.assertEqual(dm_hits, [], f"Unexpected DM_* switches in {p}: {dm_hits}")

    def test_pkg_header_and_runtime_contracts(self) -> None:
        hdr = PKG_H.read_text(encoding="utf-8")
        self.assertIn("HYPER_GOV_ANE_PKG_HASH", hdr)
        self.assertIn("HYPER_GOV_ANE_PKG_HASH32", hdr)
        self.assertIn("k_hyper_gov_ane_files[]", hdr)
        self.assertIn("k_hyper_gov_c1_w[", hdr)
        self.assertIn("k_hyper_gov_chead_w[", hdr)

        src = GOV_M.read_text(encoding="utf-8")
        self.assertIn('dispatch_queue_create("nx18.hypergov.ane", attr)', src)
        self.assertIn("QOS_CLASS_USER_INITIATED", src)
        self.assertIn("nvn_ane_load_mlmodelc(", src)
        self.assertIn("nvn_ane_eval_f16(", src)
        self.assertIn("nvn_ane_free(", src)
        self.assertIn("UIApplicationDidEnterBackgroundNotification", src)
        self.assertNotIn("g_hgov_w32", src)
        self.assertIn("out_y12_bits", src)
        self.assertIn("hgov_sanitize_f16_01", src)

    def test_gameplay_log_parser_roundtrip(self) -> None:
        import importlib.util

        spec = importlib.util.spec_from_file_location("hgov_builder_bp13", BUILDER)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        hex_win16 = "".join(f"{min(255, c * 16 + t):02x}" for c in range(16) for t in range(16))
        hex_win32 = "".join(f"{min(255, c * 16 + (t // 2)):02x}" for c in range(16) for t in range(32))
        sample_log = (
            "[dm] [nvn] present tick 60 Hz, interval mode display\n"
            "[dm] [nvn] RT aggregate budget clamp: slot 2 7.63 -> 3.84 ms\n"
            "[dm] audio #0 device callbacks 2000: 256-256 frames each; in these 2000, 42 underruns, 100.0 ms zero-padded\n"
            "[dm] [nvn] summary at 60 s, frame 3000: 54.2 fps, p99 21.50 ms, dropped 8; footprint 2414 MiB; thermal 1\n"
            "[dm] [bowser] summary at 60 s: evals=200(ane=198 cpu=2 sleep=0) ph=3 pr=4 sh=4 trims=1 rb=0 ahc=1/4 r=-0.25 w=0.050 adm=0xf gr=880\u2030 gr_trims=1\n"
            f"[dm] [bowser-win] tid=01005ca01580e000 ev=32 th=0 lp=0 fg=0 fps=59.9/60.0 mg=2.40 pclk=0.95 w=0.45 r=+0.31 dm=0 au=0 tr=0 bkt=1 x16={hex_win16}\n"
            f"[dm] [bowser-win] tid=01005ca01580e000 ev=48 th=0 lp=0 fg=0 fps=59.9/60.0 mg=2.40 pclk=0.95 w=0.45 r=+0.31 dm=0 au=0 tr=0 bkt=1 x32={hex_win32}\n"
        )
        with tempfile.TemporaryDirectory(prefix="bp13_log_parse_") as td:
            lp = Path(td) / "sample_log.txt"
            lp.write_text(sample_log, encoding="utf-8")
            wins, outs, stats = mod.parse_gameplay_logs([lp])
            self.assertEqual(stats["files"], 1)
            self.assertEqual(stats["summary_anchors"], 1)
            self.assertEqual(stats["bowser_win"], 2)
            self.assertEqual(len(wins), 3)
            self.assertEqual(len(outs), 3)
            self.assertEqual(len(wins[1][0]), 32)
            self.assertEqual(len(wins[2][0]), 32)
            self.assertAlmostEqual(wins[1][0][16], 0.0, places=4)
            self.assertAlmostEqual(wins[1][15][31], 1.0, places=4)
            self.assertAlmostEqual(wins[2][0][0], 0.0, places=4)
            self.assertAlmostEqual(wins[2][15][31], 1.0, places=4)

    def test_causal_revin_stats_no_future_leak(self) -> None:
        import importlib.util

        spec = importlib.util.spec_from_file_location("hgov_builder_revin", BUILDER)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        w_a = [[0.1 + 0.02 * t + 0.03 * c for t in range(32)] for c in range(16)]
        w_b = [list(row) for row in w_a]
        for c in range(16):
            w_b[c][31] = 0.99  # perturb only future final sample
        ra = mod.compute_causal_revin_stats([w_a])
        rb = mod.compute_causal_revin_stats([w_b])
        self.assertEqual(ra["window_count"], 1)
        self.assertEqual(ra["prefix_sigma"], rb["prefix_sigma"])

    def test_bowser_summary_gr_capture_and_py_eval_grid_sanitization(self) -> None:
        import importlib.util
        import math

        spec = importlib.util.spec_from_file_location("hgov_builder_gr_san", BUILDER)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        line = (
            "[dm] [bowser] summary at 60 s: evals=200(ane=198 cpu=2 sleep=0) ph=3 pr=4 sh=4 "
            "trims=1 rb=0 ahc=1/4 r=-0.25 w=0.050 adm=0xf gr=880\u2030 gr_trims=1"
        )
        m = mod._RE_BOWSER_SUMMARY.search(line)
        self.assertIsNotNone(m)
        assert m is not None
        self.assertEqual(m.group(7), "880")

        weights, _, _ = mod._load_pkg_header_weights(PKG_H)
        bad_grid = [
            [
                math.nan if (c + t) % 3 == 0 else (math.inf if (c + t) % 3 == 1 else -math.inf)
                for t in range(mod.WIN_LEN)
            ]
            for c in range(mod.IN_CH)
        ]
        out = mod._py_eval_grid(weights, bad_grid)
        self.assertEqual(len(out), mod.OUT_CH)
        self.assertTrue(all(math.isfinite(v) for v in out), f"non-finite output: {out}")
        self.assertNotEqual(out, [1.0] * mod.OUT_CH)

    def test_coreai_single_region_fusion_and_doctor(self) -> None:
        import os
        import shutil

        coreai_py = Path("/Volumes/LaCie/Antigravity/tools/coreai-venv/bin/python")
        if not coreai_py.exists() or shutil.which("xcrun") is None:
            self.skipTest("coreai-venv or xcrun not available")
        if subprocess.run(["xcrun", "--find", "coreai-build"], capture_output=True).returncode != 0:
            self.skipTest("coreai-build not available")

        env = dict(os.environ)
        env["USE_OS_COREAI"] = "1"
        env["ENABLE_DEBUG_INFO"] = "1"
        with tempfile.TemporaryDirectory(prefix="w54_coreai_doctor_") as td:
            tdir = Path(td).resolve()
            wpt = tdir / "hgov_w.pt"
            aim = tdir / "HyperGovAneNet.aimodel"
            r = subprocess.run(
                [
                    str(coreai_py),
                    "-B",
                    str(BUILDER),
                    "--extract-header-weights",
                    str(wpt),
                    "--export-aimodel",
                    str(aim),
                ],
                capture_output=True,
                text=True,
                env=env,
            )
            self.assertEqual(r.returncode, 0, f"doctor failed:\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}")
            self.assertIn("ane_regions=[1]", r.stdout)
            self.assertIn("fp32=0", r.stdout)
            self.assertIn("ok=True", r.stdout)


@unittest.skipUnless(sys.platform == "darwin", "CoreML ANE hardware tests run on macOS arm64")
class TestW54HyperGovCoreAiAneDarwin(unittest.TestCase):
    def test_ane_eval_parity_and_reload_cycle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w54_ane_gov_") as td:
            tdir = Path(td)
            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(HARNESS_M, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{HOST_DIR}", f"-I{NVN_DIR}",
                    str(src), str(GOV_M), str(ANE_M),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            if run.stdout:
                sys.stdout.write("\n[W54-2 ANE]\n" + run.stdout)
                sys.stdout.flush()
            self.assertEqual(run.returncode, 0, f"harness failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
            self.assertIn("0 failed", run.stdout)


if __name__ == "__main__":
    unittest.main()
