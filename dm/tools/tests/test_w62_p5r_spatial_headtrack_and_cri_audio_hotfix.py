#!/usr/bin/env python3
"""W62-P5R-1 regression suite:
- AUSpatialMixer Head Tracked continuous [FL, FR] bed (no -2.4 dB pumping / head-tracking collapse on C/SFX pauses)
- 32-frame wake crossfade out of silent-surround bypass (eliminates 8,346-LSB hard-zero cliff after AudioUnitReset)
- hle_fs.c fs_zstd_amp_target_qos protection for Switch prio <= 43 audio/CRIWARE streamer threads (prio 36 / 40)
- hle_audio.c guest AudioOut / OutputStream feeder QoS promotion (prio <= 45)
"""

from __future__ import annotations

import os
import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
IS_DARWIN_ARM64 = (platform.system() == "Darwin" and platform.machine() == "arm64")


def _read(rel: str) -> str:
    return (REPO / rel).read_text(encoding="utf-8")


def _fn_body(src: str, sig: str) -> str:
    idx = src.index(sig)
    brace = src.index("{", idx)
    depth = 0
    for i in range(brace, len(src)):
        ch = src[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[brace : i + 1]
    raise AssertionError(f"Unbalanced braces for {sig}")


def _compile_and_run_darwin(
    name: str,
    sources: dict[str, str],
    extra_flags: tuple[str, ...] = (),
) -> str:
    with tempfile.TemporaryDirectory(prefix=f"w62_p5r_{name}_") as td:
        td_path = Path(td)
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01005CA01580E000", str(td_path / "game_profile.h")],
            check=True,
            capture_output=True,
            text=True,
        )
        c_files: list[str] = []
        for fname, code in sources.items():
            fp = td_path / fname
            fp.write_text(code, encoding="utf-8", newline="\n")
            c_files.append(str(fp))
        bin_path = td_path / name
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            f"-I{td_path}",
            f"-I{HOST_DIR}",
            *c_files,
            *extra_flags,
            "-o",
            str(bin_path),
        ]
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0:
            raise AssertionError(
                f"Compile failed ({name}):\ncmd={' '.join(cmd)}\nstdout:\n{res.stdout}\nstderr:\n{res.stderr}"
            )
        run = subprocess.run([str(bin_path)], capture_output=True, text=True, env={**os.environ, "DM_AUDIO": "0"})
        if run.returncode != 0:
            raise AssertionError(
                f"Run failed ({name}, rc={run.returncode}):\nstdout:\n{run.stdout}\nstderr:\n{run.stderr}"
            )
        return run.stdout + run.stderr


class TestW62P5RStaticContracts(unittest.TestCase):
    def test_spatial_head_tracked_continuity_and_wake_crossfade_contracts(self) -> None:
        sp = _read("dm/host/hle_spatial.c")
        self.assertNotIn("\r", sp)
        deint = _fn_body(sp, "static uint16_t sp_deinterleave_chunk(")
        self.assertIn("unsigned n, float c_gain, uint16_t *front_out)", sp)
        self.assertIn("v_front", deint)
        self.assertIn("if (front_out) *front_out = front_or;", deint)

        render = _fn_body(sp, "int dm_spatial_render_s16(")
        self.assertIn("int can_silent_bypass = (surr == 0u) && (!ctx->head_tracked || front == 0u);", render)
        self.assertIn("int waking_silent = 0;", render)
        self.assertIn("waking_silent = ctx->was_silent_bypass;", render)
        self.assertIn("else if (waking_silent)", render)
        self.assertIn("sp_crossfade_s16(out_lr, ctx->fold_lr, out_lr, n, 32u);", render)
        self.assertIn("AudioUnitReset(ctx->mixer, kAudioUnitScope_Global, 0)", render)

    def test_fs_zstd_amp_protects_audio_and_cri_streamers(self) -> None:
        fs = _read("dm/host/hle_fs.c")
        self.assertNotIn("\r", fs)
        target = _fn_body(fs, "static inline int fs_zstd_amp_target_qos(")
        self.assertIn("if (prio < 44) return 0;", target)
        self.assertNotIn("if (prio < 36) return 0;", target)

        enter = _fn_body(fs, "static inline fs_zstd_qos_guard_t fs_zstd_qos_enter(")
        self.assertIn("((unsigned)g.prev_qos < (unsigned)target)", enter)
        self.assertIn("g.prev_qos != QOS_CLASS_USER_INTERACTIVE", enter)
        self.assertIn("thr_cur_prio", enter)
        self.assertNotIn("svc_thread", fs)

    def test_audio_guest_feeder_qos_promotion_contracts(self) -> None:
        au = _read("dm/host/hle_audio.c")
        self.assertNotIn("\r", au)
        self.assertIn("__attribute__((weak)) int dm_thread_promote_audio_qos_below(int max_prio)", au)
        append_body = _fn_body(au, 'HLE_FORCE("_ZN2nn5audio20AppendAudioOutBufferEPNS0_8AudioOutEPNS0_14AudioOutBufferE"')
        self.assertIn("if (a->allow_early_release) dm_thread_promote_audio_qos_below(52);", append_body)
        write_body = _fn_body(au, 'HLE_FORCE("_ZN2nn5audio17WriteOutputStreamEPNS0_16OutputStreamTypeEPKvi"')
        self.assertIn("dm_thread_promote_audio_qos_below(52)", write_body)


@unittest.skipUnless(IS_DARWIN_ARM64, "Darwin arm64 native runtime harnesses run on Apple Silicon")
class TestW62P5RDarwinArm64Runtime(unittest.TestCase):
    def test_head_tracked_bgm_continuity_and_fixed_wake_crossfade(self) -> None:
        driver = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "dm_spin.h"
#include "spatial_audio.h"
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000ull; }

#include "hle_spatial.c"

static double rms_lr(const int16_t *lr, unsigned n) {
    double s = 0.0;
    for (unsigned i = 0; i < n; i++) {
        double l = (double)lr[2u * i];
        double r = (double)lr[2u * i + 1u];
        s += 0.5 * (l * l + r * r);
    }
    return sqrt(s / (double)n);
}

static int max_step_s16(const int16_t *lr, unsigned n, int16_t prev_l, int16_t prev_r) {
    int mx = 0;
    int dl0 = abs((int)lr[0] - (int)prev_l);
    int dr0 = abs((int)lr[1] - (int)prev_r);
    if (dl0 > mx) mx = dl0;
    if (dr0 > mx) mx = dr0;
    for (unsigned i = 1; i < n; i++) {
        int dl = abs((int)lr[2u * i] - (int)lr[2u * (i - 1u)]);
        int dr = abs((int)lr[2u * i + 1u] - (int)lr[2u * (i - 1u) + 1u]);
        if (dl > mx) mx = dl;
        if (dr > mx) mx = dr;
    }
    return mx;
}

static void fill_p5r_chunk(int16_t *src, unsigned n, uint64_t sample_base, int bgm_on, int voice_on) {
    memset(src, 0, (size_t)n * 6u * sizeof(int16_t));
    for (unsigned i = 0; i < n; i++) {
        double t = (double)(sample_base + i) / 48000.0;
        if (bgm_on) {
            int16_t s = (int16_t)lrint(12000.0 * sin(2.0 * M_PI * 375.0 * t));
            src[6u * i + 0] = s;
            src[6u * i + 1] = s;
        }
        if (voice_on) {
            src[6u * i + 2] = (int16_t)lrint(8000.0 * sin(2.0 * M_PI * 750.0 * t));
        }
    }
}

int main(void) {
    enum { N = 128 };
    int16_t src[N * 6];
    int16_t out[N * 2];

    // 1. Head Tracked mode under Bowser LIGHT tier (tail_need = 2 chunks = 5.33 ms, P5R AirPods scenario)
    atomic_store(&dm_thermal_level_line_.v, 0);
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    assert(dm_gov_spatial_audio_tier(0, 0, 0) == NX_GOV_SPATIAL_LIGHT);

    dm_spatial_audio_set("tracked");
    dm_spatial_ctx *ctx = NULL;
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES_SYS_SPATIAL, 1, 48000.0);
    assert(ctx != NULL && ctx->head_tracked == 1);

    // Warm up pure [FL, FR] BGM through AUSpatialMixer to get steady-state RMS reference
    uint64_t pos = 0;
    for (int b = 0; b < 8; b++) {
        fill_p5r_chunk(src, N, pos, 1, 0);
        assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
        assert(ctx->was_silent_bypass == 0);
        pos += N;
    }
    double ref_bgm_rms = rms_lr(out, N);
    assert(ref_bgm_rms > 7000.0);

    // Toggle C dialogue bursts ON/OFF while [FL, FR] BGM plays continuously for 40 chunks
    int16_t prev_l = out[2 * (N - 1)], prev_r = out[2 * (N - 1) + 1];
    int worst_wake_step = 0;
    double min_pause_ratio = 10.0, max_pause_ratio = 0.0;
    for (int b = 0; b < 40; b++) {
        int phase = b % 14;
        int voice_on = (phase < 6);
        int prev_voice = (b > 0) ? (((b - 1) % 14) < 6) : 0;
        fill_p5r_chunk(src, N, pos, 1, voice_on);
        assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
        assert(ctx->was_silent_bypass == 0);
        if (voice_on && !prev_voice) {
            int st = max_step_s16(out, 16, prev_l, prev_r);
            if (st > worst_wake_step) worst_wake_step = st;
        }
        if (!voice_on && phase >= 9) {
            double ratio = rms_lr(out, N) / ref_bgm_rms;
            if (ratio < min_pause_ratio) min_pause_ratio = ratio;
            if (ratio > max_pause_ratio) max_pause_ratio = ratio;
        }
        prev_l = out[2 * (N - 1)];
        prev_r = out[2 * (N - 1) + 1];
        pos += N;
    }
    // BGM amplitude stays locked (< 0.25 dB drift vs prior -2.4 dB pumping!) and zero hard cutout on voice wake
    assert(min_pause_ratio > 0.97 && max_pause_ratio < 1.03);
    assert(worst_wake_step < 2400);

    // True all-6-channel silence MUST still engage was_silent_bypass in Head Tracked mode
    for (int b = 0; b < 6; b++) {
        fill_p5r_chunk(src, N, pos, 0, 0);
        assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
        pos += N;
    }
    assert(ctx->was_silent_bypass == 1);
    for (unsigned i = 0; i < N * 2; i++) assert(out[i] == 0);

    // Wake from true silence -> smooth non-zero render
    fill_p5r_chunk(src, N, pos, 1, 1);
    assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
    assert(ctx->was_silent_bypass == 0);
    assert(rms_lr(out, N) > 5000.0);
    dm_spatial_dispose(&ctx);

    // 2. Fixed mode (ctx->head_tracked == 0) in LIGHT tier: silent-surround bypass still works,
    //    AND waking from was_silent_bypass applies 32-frame crossfade (no 8,346-LSB hard-zero cliff!)
    dm_spatial_audio_set("fixed");
    dm_spatial_sync(&ctx, DM_SP_PORT_HEADPHONES, 1, 48000.0);
    assert(ctx != NULL && ctx->head_tracked == 0);

    pos = 0;
    for (int b = 0; b < 6; b++) {
        fill_p5r_chunk(src, N, pos, 1, 0);
        assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
        if (b >= 3) {
            assert(ctx->was_silent_bypass == 1);
            for (unsigned i = 0; i < N; i++) {
                assert(out[2u * i] == src[6u * i + 0]);
                assert(out[2u * i + 1u] == src[6u * i + 1]);
            }
        }
        prev_l = out[2 * (N - 1)];
        prev_r = out[2 * (N - 1) + 1];
        pos += N;
    }
    // Wake C dialogue on chunk 6 while [FL, FR] BGM continues: out[0] must match fold_lr (smooth continuity, no cliff!)
    fill_p5r_chunk(src, N, pos, 1, 1);
    assert(dm_spatial_render_s16(ctx, out, src, 6, N, 0) == 1);
    assert(ctx->was_silent_bypass == 0);
    int fixed_wake_boundary_step = abs((int)out[0] - (int)prev_l);
    int fixed_wake_boundary_step_r = abs((int)out[1] - (int)prev_r);
    int fixed_wake_max_step = max_step_s16(out, 32, prev_l, prev_r);
    assert(fixed_wake_boundary_step < 1500);
    assert(fixed_wake_boundary_step_r < 1500);
    assert(fixed_wake_max_step < 2600);

    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    dm_spatial_dispose(&ctx);

    printf("PASS: w62_p5r_spatial (ht_ratio=[%.4f,%.4f] ht_wake_step=%d fixed_wake_bstep=%d fixed_wake_max=%d)\n",
           min_pause_ratio, max_pause_ratio, worst_wake_step, fixed_wake_boundary_step, fixed_wake_max_step);
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "spatial_p5r",
            {"driver.c": driver},
            extra_flags=(
                "-Wno-missing-field-initializers",
                "-fsanitize=address,undefined",
                "-framework", "AudioToolbox",
                "-framework", "CoreAudio",
                "-framework", "CoreFoundation",
                "-lm",
            ),
        )
        self.assertIn("PASS: w62_p5r_spatial", out)

    def test_fs_zstd_amp_target_qos_protects_cri_streamers(self) -> None:
        fs_src = _read("dm/host/hle_fs.c")
        m = re.search(
            r"static inline int fs_zstd_amp_target_qos\(.*?\n\}",
            fs_src,
            re.S,
        )
        self.assertIsNotNone(m)
        assert m is not None
        fn_code = m.group(0)
        driver = f"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include <assert.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/qos.h>

{fn_code}

int main(void) {{
    const size_t big = 512u << 10;
    const size_t small = 64u << 10;

    // P5R CRI Server Manager (prio 36), primary CRI FS File Access (prio 40), and all prio <= 43
    // high-priority audio/media streamer threads must NEVER be steered off USER_INTERACTIVE.
    const int protected_prios[] = {{0, 16, 28, 36, 40, 43}};
    for (size_t i = 0; i < sizeof(protected_prios) / sizeof(protected_prios[0]); i++) {{
        int p = protected_prios[i];
        assert(fs_zstd_amp_target_qos(big, NX_GOV_PHASE_STEADY_3D, 0x1005u, p) == 0);
        assert(fs_zstd_amp_target_qos(big, NX_GOV_PHASE_LOADING_0FPS, 0x1005u, p) == 0);
    }}

    // Background / worker threads (prio >= 44) still get 0-FPS loading boost and STEADY_3D utility steering.
    const int worker_prios[] = {{44, 48, 52, 59}};
    for (size_t i = 0; i < sizeof(worker_prios) / sizeof(worker_prios[0]); i++) {{
        int p = worker_prios[i];
        assert(fs_zstd_amp_target_qos(big, NX_GOV_PHASE_LOADING_0FPS, 0x1005u, p) == (int)QOS_CLASS_USER_INITIATED);
        assert(fs_zstd_amp_target_qos(big, NX_GOV_PHASE_STEADY_3D, 0x1005u, p) == (int)QOS_CLASS_UTILITY);
        assert(fs_zstd_amp_target_qos(small, NX_GOV_PHASE_STEADY_3D, 0x1005u, p) == 0);
        assert(fs_zstd_amp_target_qos(big, NX_GOV_PHASE_STEADY_3D, 0x1001u, p) == 0);
    }}

    puts("PASS: w62_p5r_fs_zstd_qos");
    return 0;
}}
"""
        out = _compile_and_run_darwin(
            "fs_zstd_qos_p5r",
            {"driver.c": driver},
            extra_flags=("-fsanitize=address,undefined",),
        )
        self.assertIn("PASS: w62_p5r_fs_zstd_qos", out)

    def test_fs_zstd_qos_enter_no_bigstack_top_overread(self) -> None:
        fs_src = _read("dm/host/hle_fs.c")
        m_target = re.search(r"static inline int fs_zstd_amp_target_qos\(.*?\n\}", fs_src, re.S)
        m_guard = re.search(r"typedef struct \{ int changed;.*?\} fs_zstd_qos_guard_t;", fs_src, re.S)
        m_enter = re.search(r"static inline fs_zstd_qos_guard_t fs_zstd_qos_enter\(.*?\n\}", fs_src, re.S)
        m_leave = re.search(r"static inline void fs_zstd_qos_leave\(.*?\n\}", fs_src, re.S)
        self.assertIsNotNone(m_target)
        self.assertIsNotNone(m_guard)
        self.assertIsNotNone(m_enter)
        self.assertIsNotNone(m_leave)
        assert m_target and m_guard and m_enter and m_leave

        driver = f"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include <assert.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/qos.h>
#include <unistd.h>

#undef TARGET_OS_IPHONE
#define TARGET_OS_IPHONE 1

static uint32_t g_test_handle = 0x101au;
static int g_test_prio = 47;
static uint32_t g_test_phase = NX_GOV_PHASE_STEADY_3D;
static int g_res_prio47 = 0;
static int g_res_prio36 = 0;

uint32_t thr_cur_handle(void) {{ return g_test_handle; }}
int thr_cur_prio(void) {{ return g_test_prio; }}

{m_target.group(0)}
{m_guard.group(0)}
{m_enter.group(0)}
{m_leave.group(0)}

__attribute__((noinline)) static void run_on_top(void) {{
    g_test_handle = 0x101au;
    g_test_prio = 47;
    g_test_phase = NX_GOV_PHASE_STEADY_3D;
    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_release);
    atomic_store_explicit(&dm_gov_ctrl_line_.phase, g_test_phase, memory_order_relaxed);
    fs_zstd_qos_guard_t g1 = fs_zstd_qos_enter(512u << 10);
    qos_class_t mid_q = QOS_CLASS_DEFAULT; int mid_r = 0;
    assert(pthread_get_qos_class_np(pthread_self(), &mid_q, &mid_r) == 0);
    g_res_prio47 = (g1.changed && mid_q == QOS_CLASS_UTILITY) ? 1 : 0;
    fs_zstd_qos_leave(g1);
    qos_class_t after_q = QOS_CLASS_DEFAULT; int after_r = 0;
    assert(pthread_get_qos_class_np(pthread_self(), &after_q, &after_r) == 0);
    assert(after_q == QOS_CLASS_USER_INITIATED);

    g_test_handle = 0x101bu;
    g_test_prio = 36;
    g_test_phase = NX_GOV_PHASE_STEADY_3D;
    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_release);
    atomic_store_explicit(&dm_gov_ctrl_line_.phase, g_test_phase, memory_order_relaxed);
    fs_zstd_qos_guard_t g2 = fs_zstd_qos_enter(512u << 10);
    qos_class_t q2 = QOS_CLASS_DEFAULT; int r2 = 0;
    assert(pthread_get_qos_class_np(pthread_self(), &q2, &r2) == 0);
    g_res_prio36 = (!g2.changed && q2 == QOS_CLASS_USER_INITIATED) ? 1 : 0;
    fs_zstd_qos_leave(g2);
}}

static void *worker_fn(void *arg) {{
    (void)arg;
    const size_t pg = (size_t)sysconf(_SC_PAGESIZE);
    const size_t stack_sz = 16u * pg;
    uint8_t *mem = mmap(NULL, stack_sz + pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(mem != MAP_FAILED);
    // Guard page placed immediately above stack top, matching dm_bigstack's upper page boundary.
    assert(mprotect(mem + stack_sz, pg, PROT_NONE) == 0);
    uintptr_t top = (uintptr_t)(mem + stack_sz);

    // Ensure starting QoS is USER_INITIATED so STEADY_3D prio 47 steers to UTILITY.
    assert(pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0) == 0);

    void (*fn)(void) = run_on_top;
    __asm__ volatile(
        "mov x9, sp\\n"
        "mov sp, %0\\n"
        "stp x9, xzr, [sp, #-16]!\\n"
        "blr %1\\n"
        "ldr x9, [sp]\\n"
        "mov sp, x9\\n"
        :
        : "r"(top), "r"(fn)
        : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7",
          "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15",
          "x16", "x17", "x30", "memory"
    );
    assert(g_res_prio47 == 1);
    assert(g_res_prio36 == 1);
    assert(munmap(mem, stack_sz + pg) == 0);
    return NULL;
}}

int main(void) {{
    pthread_t th;
    assert(pthread_create(&th, NULL, worker_fn, NULL) == 0);
    assert(pthread_join(th, NULL) == 0);
    puts("PASS: w62_fs_zstd_qos_enter_bigstack_top");
    return 0;
}}
"""
        out = _compile_and_run_darwin(
            "fs_zstd_qos_bigstack_top",
            {"driver.c": driver},
            extra_flags=("-fsanitize=address,undefined",),
        )
        self.assertIn("PASS: w62_fs_zstd_qos_enter_bigstack_top", out)

    def test_audio_feeder_qos_promotion_guest_only(self) -> None:
        mock_tu = r"""
#include <stdatomic.h>

_Atomic int g_promote_calls;
_Atomic int g_promote_last_prio;
void dm_thread_promote_audio_qos_below(int max_prio) {
    atomic_fetch_add(&g_promote_calls, 1);
    atomic_store(&g_promote_last_prio, max_prio);
}
"""
        driver = r"""
#define NX_DM_GOV_STRONG 1
#include "hle.h"
#include "dm_gov.h"
#include "dm_spin.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

uint64_t g_t0_ns = 0;
uint64_t now_ns(void) { return 1000000000ull; }
__thread _Atomic int dm_host_work;
module_t *g_mod;
int g_nmod;
module_t *module_of(const void *p) { (void)p; return NULL; }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void dm_audio_device_changed(void) {}
void dm_bigstack_enter(void) {}
void *dm_bigstack_caller(void *lr) { return lr; }
void hle_bind_system_event(void *ev, int ac) { (void)ev; (void)ac; }
void hle_signal_system_event(void *ev) { (void)ev; }
int hle_signal_bound_system_event(void *ev) { (void)ev; return 1; }

static struct { const void *k; void *v; } g_map[16];
void objmap_put(const void *k, void *v) {
    for (int i = 0; i < 16; i++) if (!g_map[i].k || g_map[i].k == k) { g_map[i].k = k; g_map[i].v = v; return; }
    abort();
}
void *objmap_get(const void *k) {
    for (int i = 0; i < 16; i++) if (g_map[i].k == k) return g_map[i].v;
    return NULL;
}
void *objmap_del(const void *k) {
    for (int i = 0; i < 16; i++) if (g_map[i].k == k) { void *v = g_map[i].v; g_map[i].k = NULL; g_map[i].v = NULL; return v; }
    return NULL;
}

extern _Atomic int g_promote_calls;
extern _Atomic int g_promote_last_prio;

#include "hle_audio.c"

int main(void) {
    // 1. Guest AudioOut append promotes prio <= 45 feeder thread
    uint8_t ao_obj[64] = {0};
    uint8_t param[8] = {0};
    *(int32_t *)param = 48000;
    *(uint16_t *)(param + 4) = 6;
    assert(h_au_Open(ao_obj, NULL, NULL, param) == RES_OK);
    int16_t pcm[240 * 6] = {0};
    aout_buf buf = {.ptr = pcm, .cap = sizeof pcm, .size = sizeof pcm};
    assert(h_au_Append(ao_obj, &buf) == 1u);
    assert(atomic_load(&g_promote_calls) == 1);
    assert(atomic_load(&g_promote_last_prio) == 52);
    h_au_Close(ao_obj);

    // 2. Host-internal dm_pcmout_append does NOT trigger guest AudioOut QoS promotion
    void *pk = dm_pcmout_open(2);
    assert(pk != NULL);
    int16_t pcm2[240 * 2] = {0};
    aout_buf buf2 = {.ptr = pcm2, .cap = sizeof pcm2, .size = sizeof pcm2};
    assert(dm_pcmout_append(pk, &buf2) == 1);
    assert(atomic_load(&g_promote_calls) == 1);
    dm_pcmout_close(pk);

    // 3. Guest SDK 21 OutputStream WriteOutputStream promotes prio <= 52 feeder thread
    uint8_t os_obj[64] = {0};
    int32_t fmt[3] = {2, 2, 48000};
    assert(h_os_Open(os_obj, NULL, NULL, 0, "AudioVirtualOutput", fmt, 1920, 0, 0) == RES_OK);
    assert(h_os_Write(os_obj, pcm2, 240) == 240);
    assert(atomic_load(&g_promote_calls) == 2);
    assert(atomic_load(&g_promote_last_prio) == 52);
    h_os_Close(os_obj);

    puts("PASS: w62_p5r_audio_qos");
    return 0;
}
"""
        out = _compile_and_run_darwin(
            "audio_qos_p5r",
            {"mock_tu.c": mock_tu, "driver.c": driver},
            extra_flags=(
                "-Wno-missing-field-initializers",
                "-Wno-unused-function",
                "-fsanitize=address,undefined",
                "-framework", "AudioToolbox",
                "-framework", "CoreAudio",
                "-framework", "CoreFoundation",
                "-lm",
                "-lpthread",
            ),
        )
        self.assertIn("PASS: w62_p5r_audio_qos", out)


if __name__ == "__main__":
    unittest.main()
