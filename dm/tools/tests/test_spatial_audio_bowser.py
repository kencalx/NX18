"""Discrete 5.1 Spatial Audio (AUSpatialMixer) + Bowser Co-Pilot + audren:u 5.1 parity tests.

Verifies:
  1. Static contracts: pure LF, 128-byte cache-line isolation (line128.py), zero RT-unsafe calls
     in dm_spatial_render_s16 and its RT helpers, dm_gov.h ABI invariants.
  2. Real Apple Silicon AUSpatialMixer (ASan + UBSan):
     - Directional 5.1 binaural separation (Headphones & BuiltInSpeakers)
     - Empirical -12 dB LFE dual-mono post-mix calibration (zero +10 dB clipping)
     - Silent-surround NEON fast bypass after tail decay (16 blocks FULL, 2 blocks LIGHT)
     - Bowser 3-tier FULL / LIGHT / BYPASS_2C transitions, 0 Hz Cold Sleep FULL preservation,
       FMV +1.0 dB Center clarity trim, click-free 32-frame crossfade, and bit-exact fold parity
  3. SDK 1 audren:u (hle_audren_sv.c) 8-channel sink_pcm parity vs 2-channel fold at 48 kHz & 32 kHz.
  4. TSan multi-threaded concurrent stress test (RT render vs Bowser/thermal/power updates).
"""
from __future__ import annotations

import importlib.util
import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
IOS_SRC = REPO / "dm" / "ios" / "Sources"
LINE128_PY = HOST / "tests" / "line128.py"

IS_DARWIN = platform.system() == "Darwin"

TOUCHED_FILES = (
    HOST / "dm_gov.h",
    HOST / "spatial_audio.h",
    HOST / "hle_spatial.c",
    HOST / "hle_audio.c",
    HOST / "hle_audren_sv.c",
    HOST / "front.h",
    HOST / "front_setting.h",
    HOST / "front_mac.m",
    IOS_SRC / "front_ios.m",
    REPO / "dm" / "ios" / "tests" / "duo" / "Sources" / "DuoRuntimeStubs.m",
    REPO / "dm" / "games" / "settings.tsv",
    REPO / "docs" / "env_switches.tsv",
    REPO / "docs" / "settings.md",
    REPO / "docs" / "reference" / "audio.md",
    Path(__file__).resolve(),
)


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _fn_body(src: str, header: str) -> str:
    i = src.index(header)
    j = src.index("{", i)
    depth = 0
    for k in range(j, len(src)):
        c = src[k]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[j : k + 1]
    raise AssertionError(f"Unclosed function: {header}")


def _compile_and_run(name: str, code: str, extra_srcs: tuple[Path, ...] = (), extra_flags: tuple[str, ...] = ()) -> str:
    with tempfile.TemporaryDirectory(prefix=f"nx_spatial_{name}_") as td:
        tdir = Path(td)
        hdr = tdir / "game_profile.h"
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
        src = tdir / f"{name}.c"
        exe = tdir / name
        src.write_text(code, encoding="utf-8")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-Wno-unused-function",
            f"-I{tdir}",
            f"-I{HOST}",
            str(src),
            *[str(p) for p in extra_srcs],
            "-framework",
            "AudioToolbox",
            "-framework",
            "CoreAudio",
            "-framework",
            "CoreFoundation",
            "-lm",
            "-lpthread",
            *extra_flags,
            "-o",
            str(exe),
        ]
        comp = subprocess.run(cmd, capture_output=True, text=True)
        if comp.returncode != 0:
            raise AssertionError(f"Compile {name} failed:\nCMD: {' '.join(cmd)}\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}")
        run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
        if run.returncode != 0:
            raise AssertionError(f"Run {name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
        return run.stdout


SPATIAL_RUNTIME_C = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "dm_spin.h"
#include "front.h"
#include "spatial_audio.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }

static _Atomic int g_mock_lp = 0;
int dm_low_power_now(void) { return atomic_load_explicit(&g_mock_lp, memory_order_relaxed); }

static void gen_tone_6ch(int16_t *buf, int stride, unsigned frames, int ch, double freq, double amp, double phase0) {
    memset(buf, 0, (size_t)frames * (size_t)stride * sizeof(int16_t));
    for (unsigned i = 0; i < frames; i++) {
        double s = sin(phase0 + 2.0 * M_PI * freq * (double)i / 48000.0) * amp * 32767.0;
        int16_t v = (int16_t)lrint(s);
        buf[(size_t)i * (size_t)stride + (size_t)ch] = v;
        if (stride == 8) {
            // Pre-clamped stereo fold in [6, 7]
            enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
            const int16_t *p = buf + (size_t)i * 8u;
            int64_t cc = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
            int64_t l = ((int64_t)p[0] * CF + cc + (int64_t)p[4] * CB) >> 15;
            int64_t r = ((int64_t)p[1] * CF + cc + (int64_t)p[5] * CB) >> 15;
            buf[(size_t)i * 8u + 6] = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
            buf[(size_t)i * 8u + 7] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
        }
    }
}

static void measure_rms(const int16_t *lr, unsigned frames, double *rms_l, double *rms_r) {
    double sl = 0.0, sr = 0.0;
    for (unsigned i = 0; i < frames; i++) {
        double l = (double)lr[2u * i];
        double r = (double)lr[2u * i + 1u];
        sl += l * l;
        sr += r * r;
    }
    *rms_l = sqrt(sl / (double)frames);
    *rms_r = sqrt(sr / (double)frames);
}

static void test_directional_separation(int port_kind, const char *mode_str) {
    dm_spatial_audio_set(mode_str);
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, port_kind, 1, 48000.0);
    assert(ctx != NULL);

    enum { N = 128, WARMUP = 6, MEAS = 6 };
    int16_t src[N * 8];
    int16_t out[N * 2];
    double l_rms[6] = {0}, r_rms[6] = {0};

    for (int ch = 0; ch < 6; ch++) {
        if (ch == 3) continue; // LFE tested separately
        double phase = 0.0;
        double sl = 0.0, sr = 0.0;
        for (int b = 0; b < WARMUP + MEAS; b++) {
            gen_tone_6ch(src, 8, N, ch, 440.0 + ch * 110.0, 0.5, phase);
            if (b == 0 && (ch == 0 || ch == 1)) {
                // Keep 5.1 bed awake across consecutive 2.0-only FL/FR probes so silent-surround bypass does not engage mid-test.
                src[2] = 1;
            }
            phase += 2.0 * M_PI * (440.0 + ch * 110.0) * (double)N / 48000.0;
            assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
            if (b >= WARMUP) {
                double bl = 0.0, br = 0.0;
                measure_rms(out, N, &bl, &br);
                sl += bl * bl;
                sr += br * br;
            }
        }
        l_rms[ch] = sqrt(sl / (double)MEAS);
        r_rms[ch] = sqrt(sr / (double)MEAS);
    }

    // Directional invariants:
    // FL (0): L > R; headphones have non-zero HRTF crossfeed on R, speakers keep discrete L separation.
    assert(l_rms[0] > r_rms[0] * 1.10);
    if (port_kind != DM_SP_PORT_SPEAKERS) {
        assert(r_rms[0] > 200.0);
    } else {
        assert(l_rms[0] > 2000.0);
    }
    // FR (1): R > L; headphones have non-zero HRTF crossfeed on L, speakers keep discrete R separation.
    assert(r_rms[1] > l_rms[1] * 1.10);
    if (port_kind != DM_SP_PORT_SPEAKERS) {
        assert(l_rms[1] > 200.0);
    } else {
        assert(r_rms[1] > 2000.0);
    }
    // C (2): strong on both ears and balanced (Personalized HRTF scans reflect real left/right ear asymmetry up to ~20%)
    double c_max = l_rms[2] > r_rms[2] ? l_rms[2] : r_rms[2];
    double c_min = l_rms[2] < r_rms[2] ? l_rms[2] : r_rms[2];
    assert(c_min > 2000.0);
    assert(fabs(l_rms[2] - r_rms[2]) / c_max < 0.25);
    // BL (4) & BR (5):
    // Headphones: direct binaural HRTF gives strict ipsilateral dominance (L > R for BL, R > L for BR).
    // BuiltInSpeakers: transaural crosstalk cancellation (XTC) drives strong anti-phase energy into
    // the contralateral speaker at mid frequencies; verify strong symmetric mirror-image response.
    if (port_kind == DM_SP_PORT_SPEAKERS) {
        assert(l_rms[4] > 2000.0 && r_rms[4] > 2000.0);
        assert(l_rms[5] > 2000.0 && r_rms[5] > 2000.0);
        assert((l_rms[4] > r_rms[4]) == (r_rms[5] > l_rms[5]));
    } else {
        assert(l_rms[4] > r_rms[4] * 1.10);
        assert(r_rms[5] > l_rms[5] * 1.10);
    }

    dm_spatial_dispose(&ctx);
    assert(ctx == NULL);
}

static void test_lfe_calibration(void) {
    dm_spatial_audio_set("fixed");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL);

    enum { N = 128 };
    int16_t src[N * 6];
    int16_t out[N * 2];
    // Feed loud 0.8 peak 60 Hz LFE tone; without bypass AUSpatialMixer would apply +10 dB and clip!
    double phase = 0.0;
    double sum_sq = 0.0, in_sq = 0.0;
    int max_diff = 0;
    for (int b = 0; b < 8; b++) {
        gen_tone_6ch(src, 6, N, 3, 60.0, 0.8, phase);
        phase += 2.0 * M_PI * 60.0 * (double)N / 48000.0;
        assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
        if (b >= 2) {
            for (int i = 0; i < N; i++) {
                int d = abs((int)out[2 * i] - (int)out[2 * i + 1]);
                if (d > max_diff) max_diff = d;
                assert(abs((int)out[2 * i]) < 12000); // zero clipping (expected peak ~6579)
                double want_s = (double)src[6 * i + 3] * (8224.0 / 32768.0);
                assert(fabs((double)out[2 * i] - want_s) <= 2.0);
                sum_sq += (double)out[2 * i] * (double)out[2 * i];
                in_sq += (double)src[6 * i + 3] * (double)src[6 * i + 3];
            }
        }
    }
    double got_rms = sqrt(sum_sq / (double)(6 * N));
    double want_rms = sqrt(in_sq / (double)(6 * N)) * (8224.0 / 32768.0);
    assert(max_diff <= 1);
    assert(fabs(got_rms - want_rms) / want_rms < 0.005);

    dm_spatial_dispose(&ctx);
}

static void test_silent_surround_fast_bypass(void) {
    dm_spatial_audio_set("fixed");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL);

    // Ensure Bowser FULL tier (cold sleep)
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    atomic_store(&dm_thermal_level_line_.v, 0);
    atomic_store(&g_mock_lp, 0);
    dm_spatial_power_poll();

    enum { N = 128 };
    int16_t src[N * 8];
    int16_t out[N * 2];

    // Feed 20 chunks with ONLY FL/FR active (C=LFE=BL=BR=0).
    for (int b = 0; b < 20; b++) {
        memset(src, 0, sizeof src);
        for (int i = 0; i < N; i++) {
            src[i * 8 + 0] = (int16_t)((i * 113 + b * 17) % 10000);
            src[i * 8 + 1] = (int16_t)(-((i * 97 + b * 23) % 10000));
        }
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
        if (b >= 17) {
            // Past 16-block tail in FULL tier: bit-exact [FL, FR] passthrough
            for (int i = 0; i < N; i++) {
                assert(out[2 * i] == src[i * 8 + 0]);
                assert(out[2 * i + 1] == src[i * 8 + 1]);
            }
        }
    }

    // Wake surround on BL -> must immediately engage AUSpatialMixer (diverges from raw FL/FR)
    memset(src, 0, sizeof src);
    for (int i = 0; i < N; i++) {
        src[i * 8 + 0] = 0;
        src[i * 8 + 1] = 0;
        src[i * 8 + 4] = (int16_t)(12000.0 * sin(2.0 * M_PI * 500.0 * (double)i / 48000.0));
    }
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    double rl = 0.0, rr = 0.0;
    measure_rms(out, N, &rl, &rr);
    assert(rl > 1000.0);

    // Switch Bowser to LIGHT tier (pre-cooling) -> tail shrinks to 2 blocks!
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
    for (int b = 0; b < 5; b++) {
        memset(src, 0, sizeof src);
        for (int i = 0; i < N; i++) {
            src[i * 8 + 0] = (int16_t)(1000 + i * 7);
            src[i * 8 + 1] = (int16_t)(-1000 - i * 5);
        }
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
        if (b >= 3) {
            for (int i = 0; i < N; i++) {
                assert(out[2 * i] == src[i * 8 + 0]);
                assert(out[2 * i + 1] == src[i * 8 + 1]);
            }
        }
    }

    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    dm_spatial_dispose(&ctx);
}

static void test_bowser_tiers_fmv_and_crossfade(void) {
    // 1. Verify dm_gov_spatial_audio_tier logic across all states
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -50);
    // Cold sleep / inactive -> FULL even if stale delta sits in ctrl line
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_FULL);
    assert(dm_gov_spatial_audio_tier(1, 0, 0) == NX_GOV_SPATIAL_FULL);
    // Hard safety rails work even in Cold Sleep
    assert(dm_gov_spatial_audio_tier(2, 0, 0) == NX_GOV_SPATIAL_BYPASS_2C);
    assert(dm_gov_spatial_audio_tier(0, 1, 0) == NX_GOV_SPATIAL_BYPASS_2C);
    assert(dm_gov_spatial_audio_tier(0, 0, 1) == NX_GOV_SPATIAL_BYPASS_2C);

    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    atomic_store(&dm_gov_ctrl_line_.therm_pressure_q10, 0);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_FULL);

    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);

    atomic_store(&dm_gov_ctrl_line_.therm_pressure_q10, 700);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
    atomic_store(&dm_gov_ctrl_line_.therm_pressure_q10, 0);

    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_COMPILE_STORM);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);

    atomic_store(&dm_gov_ctrl_line_.ah_cadence, NX_GOV_AHC_PCORE_FLOOR);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);
    atomic_store(&dm_gov_ctrl_line_.ah_cadence, 0u);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_FULL);

    // 2. FMV +1.0 dB Center clarity boost in FULL, disabled in LIGHT
    dm_spatial_audio_set("fixed");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL);

    enum { N = 128 };
    int16_t src[N * 8];
    int16_t out[N * 2];

    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_STEADY_3D);
    double phase = 0.0, rms_game = 0.0, rms_fmv = 0.0, rms_light = 0.0;
    for (int b = 0; b < 10; b++) {
        gen_tone_6ch(src, 8, N, 2, 750.0, 0.4, phase);
        phase += 2.0 * M_PI * 750.0 * (double)N / 48000.0;
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
        if (b == 9) { double l, r; measure_rms(out, N, &l, &r); rms_game = 0.5 * (l + r); }
    }
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_FMV_VIDEO);
    for (int b = 0; b < 8; b++) {
        gen_tone_6ch(src, 8, N, 2, 750.0, 0.4, phase);
        phase += 2.0 * M_PI * 750.0 * (double)N / 48000.0;
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
        if (b == 7) { double l, r; measure_rms(out, N, &l, &r); rms_fmv = 0.5 * (l + r); }
    }
    double fmv_ratio = rms_fmv / rms_game;
    if (!(fmv_ratio > 1.09 && fmv_ratio < 1.15)) {
        fprintf(stderr, "fmv_ratio=%.4f rms_game=%.1f rms_fmv=%.1f\n", fmv_ratio, rms_game, rms_fmv);
        assert(fmv_ratio > 1.09 && fmv_ratio < 1.15);
    }

    atomic_store(&dm_gov_ctrl_line_.therm_pressure_q10, 700);
    for (int b = 0; b < 8; b++) {
        gen_tone_6ch(src, 8, N, 2, 750.0, 0.4, phase);
        phase += 2.0 * M_PI * 750.0 * (double)N / 48000.0;
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
        if (b == 7) { double l, r; measure_rms(out, N, &l, &r); rms_light = 0.5 * (l + r); }
    }
    assert(fabs(rms_light / rms_game - 1.0) < 0.03);
    atomic_store(&dm_gov_ctrl_line_.therm_pressure_q10, 0);
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_STEADY_3D);

    // 3. Click-free 32-frame crossfade FULL -> BYPASS_2C -> FULL + bit-exact steady BYPASS_2C
    // Steady DC-like smooth low-frequency signal on FL+C+BL so step discontinuity would stand out clearly.
    for (int b = 0; b < 4; b++) {
        gen_tone_6ch(src, 8, N, 2, 200.0, 0.5, phase);
        phase += 2.0 * M_PI * 200.0 * (double)N / 48000.0;
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    }
    int16_t prev_l = out[2 * (N - 1)];

    // Trigger thermal >= 2 -> BYPASS_2C
    atomic_store(&dm_thermal_level_line_.v, 2);
    gen_tone_6ch(src, 8, N, 2, 200.0, 0.5, phase);
    phase += 2.0 * M_PI * 200.0 * (double)N / 48000.0;
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    assert(dm_spatial_audio_why() == DM_SP_WHY_HEAT);
    // Check no harsh discontinuity across transition boundary or crossfade ramp
    int max_step_down = abs((int)out[0] - (int)prev_l);
    for (int i = 1; i < 40; i++) {
        int d = abs((int)out[2 * i] - (int)out[2 * (i - 1)]);
        if (d > max_step_down) max_step_down = d;
    }
    assert(max_step_down < 2000);
    // After the 32-frame ramp, samples match sink_pcm[6..7] bit-for-bit!
    for (int i = 32; i < N; i++) {
        assert(out[2 * i] == src[i * 8 + 6]);
        assert(out[2 * i + 1] == src[i * 8 + 7]);
    }
    // Next block in steady BYPASS_2C matches [6..7] for all N frames
    gen_tone_6ch(src, 8, N, 2, 200.0, 0.5, phase);
    phase += 2.0 * M_PI * 200.0 * (double)N / 48000.0;
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    for (int i = 0; i < N; i++) {
        assert(out[2 * i] == src[i * 8 + 6]);
        assert(out[2 * i + 1] == src[i * 8 + 7]);
    }

    // Check Low Power Mode and Battery Saver why codes
    atomic_store(&dm_thermal_level_line_.v, 0);
    atomic_store(&g_mock_lp, 1);
    dm_spatial_power_poll();
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    assert(dm_spatial_audio_why() == DM_SP_WHY_LOW_POWER);

    atomic_store(&g_mock_lp, 0);
    setenv("DM_PRESET", "battery", 1);
    dm_spatial_power_poll();
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    assert(dm_spatial_audio_why() == DM_SP_WHY_BATTERY);
    unsetenv("DM_PRESET");
    dm_spatial_power_poll();

    // Return BYPASS_2C -> FULL (32-frame crossfade back)
    prev_l = out[2 * (N - 1)];
    gen_tone_6ch(src, 8, N, 2, 200.0, 0.5, phase);
    assert(dm_spatial_render_s16(ctx, out, src, 8, N, 0) == 1);
    int boundary_jump = abs((int)out[0] - (int)prev_l);
    assert(boundary_jump < 500);
    int max_step_up = boundary_jump;
    for (int i = 1; i < 40; i++) {
        int d = abs((int)out[2 * i] - (int)out[2 * (i - 1)]);
        if (d > max_step_up) max_step_up = d;
    }
    assert(max_step_up < 4000);
    assert(dm_spatial_audio_why() == DM_SP_WHY_ACTIVE_FIXED || dm_spatial_audio_why() == DM_SP_WHY_ACTIVE_PERSONAL_FIXED);

    // Check multichannel passthrough & speakers status codes
    dm_spatial_sync(&ctx, DM_SP_PORT_MULTICHANNEL, 1, 48000.0);
    assert(ctx == NULL);
    assert(dm_spatial_audio_why() == DM_SP_WHY_PASSTHROUGH_51);

    dm_spatial_audio_set("auto");
    dm_spatial_sync(&ctx, DM_SP_PORT_SPEAKERS, 1, 48000.0);
    assert(ctx == NULL);
    assert(dm_spatial_audio_why() == DM_SP_WHY_SPEAKERS_STEREO);

    dm_spatial_audio_set("off");
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx == NULL);
    assert(dm_spatial_audio_why() == DM_SP_WHY_OFF);
}

int main(void) {
    _Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "ctrl 128B");
    _Static_assert(sizeof(dm_gov_telem_line_t) == 128, "telem 128B");
    test_directional_separation(DM_SP_PORT_HEADPHONES, "fixed");
    test_directional_separation(DM_SP_PORT_SPEAKERS, "fixed");
    test_lfe_calibration();
    test_silent_surround_fast_bypass();
    test_bowser_tiers_fmv_and_crossfade();
    puts("PASS: spatial_audio_runtime");
    return 0;
}
"""


AUDREN_SV_PARITY_C = r"""
#define NX_DM_GOV_STRONG 1
#include "hle.h"
#include "dm_gov.h"
#include "dm_spin.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }

// Stubs required by hle_audren_sv.c
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) { (void)fn; (void)arg; (void)prio; (void)stack_size; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open(int ch) { (void)ch; return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t revision) { (void)p; (void)revision; return 0x10000; }
uint32_t hle_new_event(uint32_t *w) { if (w) *w = 2; return 1; }
uint32_t hle_dup_readable_handle(uint32_t r) { return r; }
int hle_signal_event_handle(uint32_t w) { (void)w; return 1; }
uint32_t sf_session(const char *name, Result (*fn)(sf_req *), void *ctx, void (*close)(void *)) { (void)name; (void)fn; (void)ctx; (void)close; return 1; }

#include "hle_audren_sv.c"

static void wrf(uint8_t *p, float v) { memcpy(p, &v, 4); }

static void run_rate_check(int rate, int samples) {
    sv_rnd *r2 = calloc(1, sizeof *r2);
    sv_rnd *r8 = calloc(1, sizeof *r8);
    assert(r2 && r8);
    r2->rate = r8->rate = rate;
    r2->samples = r8->samples = samples;
    r2->nmixbuf = r8->nmixbuf = 6;
    r2->nmix = r8->nmix = 1;
    r2->nsink = r8->nsink = 1;
    r2->nvoice = r8->nvoice = 6;
    r2->ncr = r8->ncr = 6;

    // 6 single-channel PCM16 voices routed 1:1 to mix buffers 0..5 -> 6-ch DeviceSink
    static int16_t tones[6][512];
    const float amps[6] = {3000.f, -2500.f, 4000.f, 5000.f, -1800.f, 2200.f};
    for (int c = 0; c < 6; c++) {
        for (int i = 0; i < 512; i++) {
            tones[c][i] = (int16_t)lrintf(amps[c] * sinf(2.f * (float)M_PI * (float)(c + 1) * (float)i / 64.f));
        }
    }

    sv_rnd *pair[2] = {r2, r8};
    for (int k = 0; k < 2; k++) {
        sv_rnd *r = pair[k];
        r->voice = calloc(6, sizeof *r->voice);
        r->cr = calloc(6, CR_IN);
        r->mix = calloc(1, MIX_IN);
        r->sink = calloc(1, SINK_IN);
        r->mb = calloc((size_t)MIXBUF * (size_t)samples, sizeof(float));
        for (int c = 0; c < 6; c++) {
            uint8_t *cr = r->cr + (size_t)c * CR_IN;
            wrf(cr + 4 + 4 * c, 1.0f);
            cr[0x64] = 1;
            sv_voice *v = &r->voice[c];
            v->inuse = 1; v->state = 0; v->valid[0] = 1;
            v->p[9] = 1; v->p[0xa] = 0; v->p[0xb] = 2; // PCM16
            wr32(v->p + 0xc, (uint32_t)rate);
            wr32(v->p + 0x18, 1);
            wrf(v->p + 0x1c, 1.0f);
            wrf(v->p + 0x20, 1.0f);
            wr32(v->p + 0x58, 0);
            wr32(v->p + 0x5c, 0xffffffffu);
            uint8_t *wb = v->p + 0x60;
            wr64(wb, (uint64_t)(uintptr_t)tones[c]);
            wr64(wb + 8, sizeof tones[c]);
            wr32(wb + 0x10, 0);
            wr32(wb + 0x14, 512);
            wb[0x18] = 1;
            wr32(v->p + 0x140, (uint32_t)c);
        }
        wrf(r->mix, 1.0f);
        wr32(r->mix + 4, (uint32_t)rate);
        wr32(r->mix + 8, 6);
        r->mix[0xc] = 1;
        wr32(r->mix + 0x10, 0);
        wr32(r->mix + 0x924, UNUSED_MIX);
        wr32(r->mix + 0x928, 0xffffffffu);
        r->sink[0] = 1; r->sink[1] = 1;
        wr32(r->sink + 0x120, 6);
        for (int c = 0; c < 6; c++) r->sink[0x124 + c] = (uint8_t)c;
    }

    int16_t out2[FRAME_MAX * 3 * 2];
    int16_t out8[FRAME_MAX * 3 * 8];
    int out_n = sv_out_frames(r2);

    for (int f = 0; f < 3; f++) {
        sv_render(r2, r2->frame);
        sv_to_48k(r2, out2);
        sv_render_sink(r8, r8->frame_sink);
        sv_to_48k_sink(r8, out8);

        int ch_seen[6] = {0};
        for (int i = 0; i < out_n; i++) {
            for (int c = 0; c < 6; c++) {
                if (abs(out8[8 * i + c]) > 500) ch_seen[c] = 1;
            }
            assert(abs((int)out8[8 * i + 6] - (int)out2[2 * i + 0]) <= 1);
            assert(abs((int)out8[8 * i + 7] - (int)out2[2 * i + 1]) <= 1);
        }
        for (int c = 0; c < 6; c++) assert(ch_seen[c] == 1);
    }

    for (int k = 0; k < 2; k++) {
        sv_rnd *r = pair[k];
        free(r->voice); free(r->cr); free(r->mix); free(r->sink); free(r->mb); free(r);
    }
}

int main(void) {
    run_rate_check(48000, 240);
    run_rate_check(32000, 160);
    puts("PASS: audren_sv_8ch_parity");
    return 0;
}
"""


TSAN_STRESS_C = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "dm_spin.h"
#include "front.h"
#include "spatial_audio.h"
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }

static _Atomic int g_mock_lp = 0;
static _Atomic int g_stop = 0;
int dm_low_power_now(void) { return atomic_load_explicit(&g_mock_lp, memory_order_relaxed); }

static void *mutator_thread(void *arg) {
    (void)arg;
    unsigned k = 0;
    while (!atomic_load_explicit(&g_stop, memory_order_acquire)) {
        atomic_store_explicit(&dm_gov_ctrl_line_.active, (k & 1u), memory_order_relaxed);
        atomic_store_explicit(&dm_gov_ctrl_line_.phase, (k % 3u) == 0u ? NX_GOV_PHASE_FMV_VIDEO : NX_GOV_PHASE_STEADY_3D, memory_order_relaxed);
        atomic_store_explicit(&dm_gov_ctrl_line_.drs_target_delta_pm, (k & 2u) ? -30 : 0, memory_order_relaxed);
        atomic_store_explicit(&dm_gov_ctrl_line_.shield_flags, (k & 4u) ? NX_GOV_SHIELD_COMPILE_STORM : 0u, memory_order_relaxed);
        atomic_store_explicit(&dm_thermal_level_line_.v, (int)(k % 3u), memory_order_relaxed);
        atomic_store_explicit(&g_mock_lp, (int)((k >> 3) & 1u), memory_order_relaxed);
        dm_spatial_power_poll();
        (void)dm_spatial_audio_why();
        k++;
    }
    return NULL;
}

int main(void) {
    dm_spatial_audio_set("fixed");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL);

    enum { N = 128 };
    int16_t src[N * 8];
    int16_t out[N * 2];
    memset(src, 0, sizeof src);
    for (int i = 0; i < N; i++) {
        src[i * 8 + 0] = (int16_t)(8000.0 * sin(2.0 * M_PI * 440.0 * (double)i / 48000.0));
        src[i * 8 + 2] = (int16_t)(6000.0 * sin(2.0 * M_PI * 660.0 * (double)i / 48000.0));
        src[i * 8 + 3] = (int16_t)(5000.0 * sin(2.0 * M_PI * 60.0 * (double)i / 48000.0));
        src[i * 8 + 4] = (int16_t)(7000.0 * sin(2.0 * M_PI * 880.0 * (double)i / 48000.0));
    }

    pthread_t th;
    assert(pthread_create(&th, NULL, mutator_thread, NULL) == 0);
    for (int b = 0; b < 600; b++) {
        assert(dm_spatial_render_s16(ctx, out, src, 8, N, (b % 25) == 0) == 1);
    }
    atomic_store_explicit(&g_stop, 1, memory_order_release);
    assert(pthread_join(th, NULL) == 0);

    dm_spatial_dispose(&ctx);
    puts("PASS: spatial_audio_tsan");
    return 0;
}
"""


class TestSpatialAudioStatic(unittest.TestCase):
    def test_pure_lf_across_touched_files(self) -> None:
        for p in TOUCHED_FILES:
            self.assertTrue(p.exists(), f"missing file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_line128_isolation_on_spatial_and_gov(self) -> None:
        mod = _load_mod("line128_spatial", LINE128_PY)
        files = [HOST / "dm_gov.h", HOST / "hle_spatial.c"]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_zero_dm_string_literals_in_dm_gov_h(self) -> None:
        pat = re.compile(r'["\'](DM_[A-Z0-9_]*[A-Z0-9])=?["\']')
        hits = pat.findall((HOST / "dm_gov.h").read_text(encoding="utf-8"))
        self.assertEqual(hits, [])

    def test_rt_render_path_has_zero_unsafe_calls(self) -> None:
        src = (HOST / "hle_spatial.c").read_text(encoding="utf-8")
        rt_headers = (
            "static OSStatus sp_input_cb(",
            "static void sp_fold_chunk_s16(",
            "static void sp_copy_front_lr_s16(",
            "static uint16_t sp_deinterleave_chunk(",
            "static void sp_mix_lfe_out_s16(",
            "static void sp_crossfade_s16(",
            "static int sp_render_mixer_chunk(",
            "int dm_spatial_render_s16(",
        )
        forbidden = (
            "malloc(",
            "calloc(",
            "realloc(",
            "free(",
            "pthread_mutex_lock(",
            "AudioUnitSetProperty(",
            "getenv(",
            "front_env_copy(",
            "LOG(",
            "NSProcessInfo",
            "dm_low_power_now(",
        )
        for hdr in rt_headers:
            body = _fn_body(src, hdr)
            for bad in forbidden:
                self.assertNotIn(bad, body, f"RT-unsafe call {bad!r} inside {hdr}")


@unittest.skipUnless(IS_DARWIN, "AUSpatialMixer tests require macOS/Apple Silicon")
class TestSpatialAudioRuntime(unittest.TestCase):
    def test_auspatialmixer_lfe_silent_bypass_and_bowser_asan_ubsan(self) -> None:
        out = _compile_and_run(
            "spatial_runtime",
            SPATIAL_RUNTIME_C,
            extra_srcs=(HOST / "hle_spatial.c",),
            extra_flags=("-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
        )
        self.assertIn("PASS: spatial_audio_runtime", out)

    def test_audren_sv_8ch_sink_parity_asan_ubsan(self) -> None:
        out = _compile_and_run(
            "audren_sv_parity",
            AUDREN_SV_PARITY_C,
            extra_flags=("-fsanitize=address,undefined", "-fno-omit-frame-pointer"),
        )
        self.assertIn("PASS: audren_sv_8ch_parity", out)

    def test_spatial_audio_tsan_concurrent_stress(self) -> None:
        out = _compile_and_run(
            "spatial_tsan",
            TSAN_STRESS_C,
            extra_srcs=(HOST / "hle_spatial.c",),
            extra_flags=("-fsanitize=thread", "-fno-omit-frame-pointer"),
        )
        self.assertIn("PASS: spatial_audio_tsan", out)


if __name__ == "__main__":
    unittest.main()
