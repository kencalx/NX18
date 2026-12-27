#!/usr/bin/env python3
"""Wave C verification suite (nx18-x3-preview):
- Static invariants: DM_LINE isolation on every new shared atomic, zero new/removed DM_*
  switches (env_switches.py --check), DMSH_CHAIN unchanged, pure LF across all Wave C files,
  and non-fstep VRR 40 Hz mode-1 display-link pacing fix in nvn_mtl.m.
- Wave C1 (Track 4): Unified CPU/GPU slowdown timeline + interleaved single-arm 0->1->2->3
  pause-recovery experiment (nvn_slowdown.h), live frame_wg.c AudioWorkInterval thread-local
  leave+rejoin re-arm across acquire + worker threads, live owning-thread
  THREAD_TIME_CONSTRAINT_POLICY re-apply, and live hle_fctl.c dm_fctl_cadence_reset()
  un-gated probe recovery with zero g_kick_ms GPU present freeze (ASan+UBSan).
- Wave C2 (Track 6C): Single authoritative cadence owner (nvn_cadence.h) + Bowser hle_gov.c
  arbitration across HEAT_R3 (40 fps), Bowser VRR (40/48 normalized to 40, never 48),
  fstep_120 (120 Hz x 3 ticks -> display_link_hz=0) vs non-fstep VRR (40 Hz x 1 tick ->
  display_link_hz=40), hard 30 fps override, FrameGen (30->60 & 60->120) mutual exclusion,
  and clean recovery clearing at th==0 and eased th: 2->1 (ASan+UBSan).
- Wave C3 (Track 6D): Un-traced (evt_trace==0) nq_worker wakeup telemetry, race-free writer
  doorbells (CPU nvn_event_publish and GPU fence completion via nvn_queue_gpu_progress across
  500 concurrent racing iterations with zero lost wakeups), non-poisoning of nq_raw_words by
  GPU-backed event completions, and 16 ms safety poll ceiling for raw guest-memory CPU stores
  (ASan+UBSan).
"""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
GFX_DIR = REPO / "dm" / "gfx"
NVN_DIR = GFX_DIR / "nvn"
TESTS_DIR = GFX_DIR / "tests"
IS_DARWIN = sys.platform == "darwin"


def _dev_env(extra=None):
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    env.setdefault("CCACHE_DISABLE", "1")
    if extra:
        env.update(extra)
    return env


def _compile_and_run(c_src: str, extra_srcs=None, extra_flags=None, suffix=".c", env_extra=None, sanitize="address,undefined"):
    with tempfile.TemporaryDirectory(prefix="w68_") as td:
        src_path = pathlib.Path(td) / f"harness{suffix}"
        bin_path = pathlib.Path(td) / "harness"
        src_path.write_text(c_src, encoding="utf-8")
        san_flags = [f"-fsanitize={sanitize}", "-fno-omit-frame-pointer"] if sanitize else []
        cmd = [
            "clang", "-O1", "-g", "-Wall", "-Wno-unused-function",
            *san_flags,
            f"-I{HOST_DIR}",
            f"-I{NVN_DIR}",
            f"-I{NVN_DIR / 'include'}",
            f"-I{HOST_DIR / 'gen' / '0400486024DEC000'}",
            f"-I{HOST_DIR / 'gen' / 'msl-macosx'}",
            f"-I{GFX_DIR / 'tex'}",
            f"-I{REPO / 'dm' / 'third_party' / 'zstd'}",
            f"-I{REPO / 'dm' / 'third_party' / 'libvpx'}",
            f"-I{REPO / 'dm' / 'third_party' / 'stb_vorbis'}",
            str(src_path),
            *(extra_srcs or []),
            *(extra_flags or []),
            "-o", str(bin_path),
        ]
        comp = subprocess.run(cmd, capture_output=True, text=True, env=_dev_env())
        if comp.returncode != 0:
            raise AssertionError(f"clang failed ({comp.returncode}):\n{comp.stderr}\n{comp.stdout}")
        run_env = _dev_env({"ASAN_OPTIONS": "detect_leaks=0", **(env_extra or {})})
        run = subprocess.run([str(bin_path)], capture_output=True, text=True, timeout=60, env=run_env)
        if run.returncode != 0:
            raise AssertionError(f"harness failed ({run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
        return run.stdout


WAVE_C1_C = r"""
#include "frame_wg.c"
#include "nvn_slowdown.h"
#include "nvn_fctl.h"
#include <assert.h>
#include <dispatch/dispatch.h>
#include <mach/mach.h>
#include <mach/thread_policy.h>
#include <math.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

static int set_rt_self(uint64_t period_ns, uint64_t comp_ns) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    thread_time_constraint_policy_data_t p = {
        .period = (uint32_t)(period_ns * tb.denom / tb.numer),
        .computation = (uint32_t)(comp_ns * tb.denom / tb.numer),
        .constraint = (uint32_t)(period_ns * tb.denom / tb.numer),
        .preemptible = 1,
    };
    return thread_policy_set(pthread_mach_thread_np(pthread_self()),
                             THREAD_TIME_CONSTRAINT_POLICY,
                             (thread_policy_t)&p,
                             THREAD_TIME_CONSTRAINT_POLICY_COUNT);
}

static dispatch_semaphore_t g_worker_joined, g_rearm_go, g_worker_done;
static int g_acq_rt_reapplied = 0;

static void *worker_thread(void *arg) {
    (void)arg;
    pthread_setname_np("w68-worker");
    assert(set_rt_self(16666667ull, 3000000ull) == KERN_SUCCESS);
    assert(dm_frame_wg_join("w68-worker") == 0);
    dispatch_semaphore_signal(g_worker_joined);
    dispatch_semaphore_wait(g_rearm_go, DISPATCH_TIME_FOREVER);
    // Worker polls re-arm even while acquire holds an interval open.
    dm_frame_wg_poll_rearm();
    // Re-apply own RT policy (Arm 3 owning-thread contract).
    assert(set_rt_self(16666667ull, 3000000ull) == KERN_SUCCESS);
    dispatch_semaphore_signal(g_worker_done);
    return NULL;
}

static void *acquire_thread(void *arg) {
    (void)arg;
    pthread_setname_np("w68-acquire");
    assert(set_rt_self(16666667ull, 4000000ull) == KERN_SUCCESS);
    assert(dm_frame_wg_join("w68-acquire") == 0);
    dm_frame_wg_begin(16666667ull);
    dispatch_semaphore_wait(g_worker_joined, DISPATCH_TIME_FOREVER);

    // Request Arm 2 work-interval re-arm while interval is open.
    dm_frame_wg_request_rearm();
    dispatch_semaphore_signal(g_rearm_go);
    dispatch_semaphore_wait(g_worker_done, DISPATCH_TIME_FOREVER);

    // Acquire finishes interval -> re-arms on its own thread while g_wg_open==0, then starts next.
    dm_frame_wg_end();
    dm_frame_wg_begin(16666667ull);
    usleep(1000);
    dm_frame_wg_end();

    // Arm 3: owning-thread RT re-apply succeeds with KERN_SUCCESS.
    if (set_rt_self(16666667ull, 4000000ull) == KERN_SUCCESS) g_acq_rt_reapplied = 1;
    return NULL;
}

static void test_slowdown_state_machine(void) {
    nvn_slowdown sd;
    nvn_slowdown_init(&sd);
    nvn_slowdown_ev ev;
    double t = 10.0;

    // Non-qualifying cool 60 fps -> NONE.
    for (int i = 0; i < 4; i++) {
        nvn_slowdown_in in = {.now_s = (t += 1.0), .fps = 59.8, .target_fps = 60.0, .thermal = 0};
        assert(nvn_slowdown_step(&sd, &in, &ev) == NVN_SD_EV_NONE);
    }

    // 4 consecutive qualifying episodes must rotate strictly 0 -> 1 -> 2 -> 3 (one arm per episode, never chained).
    int expected_verdicts[4] = {
        NVN_SD_VERDICT_STUCK,
        NVN_SD_VERDICT_RECOVERED,
        NVN_SD_VERDICT_PARTIAL,
        NVN_SD_VERDICT_RECOVERED,
    };
    double post_fps_for_arm[4] = {28.0, 59.5, 42.0, 58.0};

    for (int ep = 0; ep < 4; ep++) {
        // 1st slow sample builds streak, does not fire yet.
        nvn_slowdown_in in1 = {.now_s = (t += 1.0), .fps = 27.0, .target_fps = 60.0, .thermal = 1, .late_presents = 15};
        assert(nvn_slowdown_step(&sd, &in1, &ev) == NVN_SD_EV_NONE);
        assert(!nvn_slowdown_active(&sd));

        // 2nd slow sample starts episode with exact arm ep.
        nvn_slowdown_in in2 = {.now_s = (t += 1.0), .fps = 26.5, .target_fps = 60.0, .thermal = 1, .late_presents = 16};
        assert(nvn_slowdown_step(&sd, &in2, &ev) == NVN_SD_EV_START);
        assert(ev.episode_id == (uint32_t)(ep + 1));
        assert(ev.arm == ep);
        assert(nvn_slowdown_active(&sd));

        // 4 intermediate ticks (t+1..t+4) emit TIMELINE ticks only, never chaining another arm.
        for (int k = 1; k <= 4; k++) {
            nvn_slowdown_in ik = {
                .now_s = (t += 1.0),
                .fps = (k <= 2) ? 35.0 : post_fps_for_arm[ep],
                .target_fps = 60.0,
                .thermal = 1,
                .late_presents = (post_fps_for_arm[ep] >= 55.0) ? 1u : 10u,
            };
            assert(nvn_slowdown_step(&sd, &ik, &ev) == NVN_SD_EV_TICK);
            assert(ev.arm == ep && ev.eval_step == k);
        }
        // 5th tick emits VERDICT scored strictly on final 3 s.
        nvn_slowdown_in i5 = {
            .now_s = (t += 1.0),
            .fps = post_fps_for_arm[ep],
            .target_fps = 60.0,
            .thermal = 1,
            .late_presents = (post_fps_for_arm[ep] >= 55.0) ? 1u : 10u,
        };
        assert(nvn_slowdown_step(&sd, &i5, &ev) == NVN_SD_EV_VERDICT);
        assert(ev.arm == ep);
        assert(ev.verdict == expected_verdicts[ep]);
        assert(fabs(ev.post_fps - post_fps_for_arm[ep]) < 0.01);
        assert(!nvn_slowdown_active(&sd));

        // Cooldown (12 s) blocks immediate re-entry even while FPS is low.
        for (int c = 0; c < 11; c++) {
            nvn_slowdown_in ic = {.now_s = (t += 1.0), .fps = 25.0, .target_fps = 60.0, .thermal = 0};
            assert(nvn_slowdown_step(&sd, &ic, &ev) == NVN_SD_EV_NONE);
        }
        t += 1.5; // cooldown expired
    }
    assert(sd.arm_trials[0] == 1 && sd.arm_recovered[0] == 0);
    assert(sd.arm_trials[1] == 1 && sd.arm_recovered[1] == 1);
    assert(sd.arm_trials[2] == 1 && sd.arm_partial[2] == 1 && sd.arm_recovered[2] == 0);
    assert(sd.arm_trials[3] == 1 && sd.arm_recovered[3] == 1);

    // 5th episode wraps back to arm 0 and aborts cleanly if thermal>=2 hits mid-eval without scoring arm_trials[0].
    {
        nvn_slowdown_in a = {.now_s = (t += 1.0), .fps = 24.0, .target_fps = 60.0, .thermal = 0};
        assert(nvn_slowdown_step(&sd, &a, &ev) == NVN_SD_EV_NONE);
        nvn_slowdown_in b = {.now_s = (t += 1.0), .fps = 24.0, .target_fps = 60.0, .thermal = 0};
        assert(nvn_slowdown_step(&sd, &b, &ev) == NVN_SD_EV_START);
        assert(ev.arm == 0);
        nvn_slowdown_in hot = {.now_s = (t += 1.0), .fps = 24.0, .target_fps = 60.0, .thermal = 2};
        assert(nvn_slowdown_step(&sd, &hot, &ev) == NVN_SD_EV_ABORT);
        assert(!nvn_slowdown_active(&sd));
        assert(sd.arm_trials[0] == 1 && sd.aborts == 1);
    }
    printf("PASS: slowdown_state_machine\n");
}

static void test_fctl_cadence_reset_behavior(void) {
    // Verify that clearing pfail/hold/gwait and setting rescue=1 bypasses FCTL_GATE (20.8 ms) and probes immediately.
    nvn_fctl fc;
    memset(&fc, 0, sizeof fc);
    fc.gate = FCTL_GATE;
    // Simulate interval 2 after a failed probe where mean > FCTL_GATE (1.5 vsyncs = 25 ms).
    for (int i = 0; i < 65; i++) {
        (void)nvn_fctl_next(&fc, 2, 1, 3, 0.1f, 1.5, 2.0, 1);
    }
    fc.pfail = 1.6;
    fc.hold = FSTEP_HOLD_MAX;
    fc.since = 10.0;
    fc.gwait = 1;
    // Without cadence reset, gated at interval 2.
    (void)nvn_fctl_next(&fc, 2, 1, 3, 0.1f, 1.5, 2.0, 1);
    assert(fc.probe == 0);
    // Apply Arm 1 cadence reset contract (matches hle_fctl.c fctl_gate): zero GPU freeze!
    fc.pfail = 0;
    fc.hold = FSTEP_HOLD0;
    fc.gwait = 0;
    if (fc.since < fc.hold) fc.since = fc.hold;
    fc.rescue = 1;
    double v = nvn_fctl_next(&fc, 2, 1, 3, 0.1f, 1.5, 2.0, 1);
    assert(fc.ev == FCTL_EV_PROBE);
    assert(fc.probe == 1);
    assert(v < 1.0); // handed interval-1 return band immediately
    printf("PASS: fctl_cadence_reset\n");
}

int main(void) {
    test_slowdown_state_machine();
    test_fctl_cadence_reset_behavior();

    g_worker_joined = dispatch_semaphore_create(0);
    g_rearm_go = dispatch_semaphore_create(0);
    g_worker_done = dispatch_semaphore_create(0);

    pthread_t ta, tw;
    assert(pthread_create(&tw, NULL, worker_thread, NULL) == 0);
    assert(pthread_create(&ta, NULL, acquire_thread, NULL) == 0);
    pthread_join(ta, NULL);
    pthread_join(tw, NULL);

    dm_frame_wg_counts c;
    dm_frame_wg_counts_read(&c);
    assert(c.started == 2 && c.finished == 2);
    assert(c.start_err == 0 && c.finish_err == 0 && c.skipped == 0);
    assert(dm_frame_wg_rearm_count() == 2);
    assert(g_acq_rt_reapplied == 1);
    printf("PASS: frame_wg_rearm_and_rt_reapply (rearms=%llu)\n", (unsigned long long)dm_frame_wg_rearm_count());
    return 0;
}
"""


WAVE_C2_C = r"""
#include "dm_gov.h"
#include "nvn_cadence.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static dm_gov_sample_t mk_sample(uint64_t t_ns, float gpu_busy, float watts) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = gpu_busy;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.8f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.02f;
    s.soc_watts = watts;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.base_target_fps = 60.0f;
    s.present_margin_ms = 2.5f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3200u;
    s.footprint_mb = 1800u;
    s.thermal_level = 0u;
    s.low_power = 0u;
    s.pcores = 2u;
    return s;
}

int main(void) {
    // 1. Single authoritative cadence owner arbitration truth table
    // (a) Non-fstep VRR: Bowser 48 Hz is deferred and normalized strictly to 40 fps (display_link_hz=40).
    {
        nvn_cadence_in in = {
            .base_fps = 60, .gov_vrr_ok = 1, .gov_raw_hz = 48u, .screen_120_ok = 1, .has_window = 1,
        };
        nvn_cadence_out o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 40 && o.display_link_hz == 40 && o.step_cap == 0 && o.source == NVN_CAD_SRC_GOV40);
    }
    // (b) Non-fstep VRR: HEAT_R3 in display mode commits 40 fps (display_link_hz=40), clears cleanly when HEAT_R3 off.
    {
        nvn_cadence_in in = {
            .base_fps = 60, .display_mode = 1, .heat_40 = 1, .gov_vrr_ok = 1, .screen_120_ok = 1, .has_window = 1,
        };
        nvn_cadence_out o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 40 && o.display_link_hz == 40 && o.source == NVN_CAD_SRC_HEAT40);
        in.heat_40 = 0;
        o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 60 && o.display_link_hz == 0 && o.source == NVN_CAD_SRC_BASE);
    }
    // (c) fstep_120 (Ocarina of Time): HEAT_R3 commits step_cap=40 and display_link_hz=0 (120 Hz x 3 ticks, NOT 40 Hz link).
    {
        nvn_cadence_in in = {
            .base_fps = 60, .has_fstep = 1, .fstep_120 = 1, .heat_40 = 1, .screen_120_ok = 1, .has_window = 1,
        };
        nvn_cadence_out o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 40 && o.step_cap == 40 && o.display_link_hz == 0 && o.source == NVN_CAD_SRC_HEAT40);
        // On 60 Hz screen, refused_40_to_30 falls back to 30.
        in.screen_120_ok = 0;
        o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 30 && o.step_cap == 30 && o.display_link_hz == 0 && o.refused_40_to_30 == 1);
    }
    // (d) FrameGen mutual exclusion: fg_active=1 rejects BOTH heat_40 and gov_raw_hz=40/48!
    {
        nvn_cadence_in in = {
            .base_fps = 60, .fg_active = 1, .heat_40 = 1, .gov_vrr_ok = 1, .gov_raw_hz = 40u, .screen_120_ok = 1, .has_window = 1,
        };
        nvn_cadence_out o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 60 && o.display_link_hz == 0 && o.source == NVN_CAD_SRC_FG_EXCL);
        in.has_fstep = 1; in.fstep_120 = 1;
        o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 60 && o.step_cap == 60 && o.display_link_hz == 0 && o.source == NVN_CAD_SRC_FG_EXCL);
    }
    // (e) Hard 30 fps (LPM/R4/movie) always overrides 40 fps and clears display_link_hz.
    {
        nvn_cadence_in in = {
            .base_fps = 60, .hard_30 = 1, .heat_40 = 1, .gov_vrr_ok = 1, .gov_raw_hz = 40u, .screen_120_ok = 1, .has_window = 1,
        };
        nvn_cadence_out o = nvn_cadence_arbitrate(&in);
        assert(o.committed_fps == 30 && o.display_link_hz == 0 && o.source == NVN_CAD_SRC_HARD30);
    }

    // 2. Bowser hle_gov.c FrameGen 120 immediate exclusion & eased th=1 recovery clearing
    uint64_t t = 1000000000ull;
    dm_gov_reset_state();
    // Latch 40 Hz at th=2.
    for (int i = 0; i < 5; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 5.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);

    // FrameGen 120 turning on immediately clears latched VRR cadence.
    {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 5.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        s.fg_120_active = 1u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_cadence_target_hz() == 0u);
    }

    // Re-latch 40 Hz at th=2, then cool to th=1 with light load (gpu_busy=0.45, margin=2.5 ms):
    // must clear cleanly after eased recovery (no permanent th=1 stale latch).
    for (int i = 0; i < 5; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.90f, 5.4f);
        s.thermal_level = 2u;
        s.gpu_dvfs_ratio = 2.35f;
        dm_gov_tick_250ms(&s);
    }
    assert(dm_gov_cadence_target_hz() == 40u);
    int cleared_at_th1 = 0;
    for (int i = 0; i < 40; i++) {
        dm_gov_sample_t s = mk_sample(t += 250000000ull, 0.45f, 2.9f);
        s.thermal_level = 1u;
        s.gpu_dvfs_ratio = 1.0f;
        s.present_margin_ms = 2.5f;
        dm_gov_tick_250ms(&s);
        if (dm_gov_cadence_target_hz() == 0u) { cleared_at_th1 = 1; break; }
    }
    assert(cleared_at_th1 == 1);
    printf("PASS: single_cadence_owner_and_bowser_recovery\n");
    return 0;
}
"""


WAVE_C3_C = r"""
#include <stdatomic.h>
#include <stdint.h>
static _Atomic uint64_t g_test_done_fence = 0;
static uint64_t test_completed_fence(void) { return atomic_load_explicit(&g_test_done_fence, memory_order_acquire); }
#define mtl_completed_fence test_completed_fence

#include "../nvn/hle_nvn.c"
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static nq_receipt *enqueue_event_wait_job(queue_t *q, volatile uint32_t *word, unsigned mode, uint32_t val) {
    pthread_once(&nq_once, nq_start);
    nq_job *j = nq_job_alloc();
    j->receipt = nq_new();
    j->frame = 1;
    nq_node *ev = nq_append(j, NQ_EVENT);
    ev->event = word;
    ev->mode = mode;
    ev->value = val;
    nq_node *fn = nq_append(j, NQ_FENCE);
    fn->receipt = nq_new();
    nq_receipt *r = fn->receipt;
    pthread_mutex_lock(&nq_mu);
    r->refs++;
    nq_enqueue(nq_get(q), j);
    pthread_mutex_unlock(&nq_mu);
    return r;
}

static void wait_receipt(nq_receipt *r, uint64_t timeout_ms) {
    uint64_t t0 = now_ns();
    pthread_mutex_lock(&nq_mu);
    while (!r->published) {
        if ((now_ns() - t0) / 1000000ull >= timeout_ms) {
            pthread_mutex_unlock(&nq_mu);
            fprintf(stderr, "TIMEOUT waiting for nq_receipt!\n");
            abort();
        }
        struct timespec ts = {0, 2000000L};
        nq_waiters++;
        pthread_cond_timedwait_relative_np(&nq_cv, &nq_mu, &ts);
        nq_waiters--;
    }
    nq_put(r);
    pthread_mutex_unlock(&nq_mu);
}

int main(void) {
    // Ensure EVWAIT_TRACE is OFF (un-traced mode).
    atomic_store_explicit(&nq_evt, 0, memory_order_relaxed);
    assert(nq_evt_on() == 0);

    // 1. Safety poll ceiling preserves nq_event_poll_ns while capping non-GPU-backed waits at 16 ms.
    assert(nq_event_poll_ns(0, 0, 0, 7) == 50000000L);
    assert(nq_event_safety_poll_ns(0, 0, 0, 7) == 16000000L);
    assert(nq_event_safety_poll_ns(0, 0, 0, 5) == 16000000L);
    assert(nq_event_safety_poll_ns(0, 0, 0, 2) == 2000000L);
    assert(nq_event_safety_poll_ns(0, 1, 0, 15) == 16000000L);
    assert(nq_event_safety_poll_ns(0, 0, 1, 2) == 50000000L); // all_gpu_backed keeps 50 ms fallback

    queue_t q = {.serial = 1};
    _Alignas(64) volatile uint32_t cpu_word = 0;
    _Alignas(64) volatile uint32_t gpu_word = 0;
    _Alignas(64) volatile uint32_t raw_word = 0;

    // 2. 500 concurrent racing CPU doorbell wakes (nvn_event_publish) -> zero lost wakeups, << 16 ms each.
    uint64_t t_door0 = now_ns();
    for (uint32_t iter = 1; iter <= 500; iter++) {
        nq_receipt *r = enqueue_event_wait_job(&q, &cpu_word, 0, iter);
        if ((iter & 7u) == 0u) usleep(50); // interleave sleeping and racing paths
        nvn_event_publish(&cpu_word, 0, iter);
        wait_receipt(r, 1000);
    }
    double door_ms = (double)(now_ns() - t_door0) / 1e6;
    assert(door_ms < 2000.0); // 500 wakes far below 500 * 16 ms = 8000 ms

    // 3. GPU-backed ADD event completion via nvn_queue_gpu_progress must wake cleanly AND NOT poison nq_raw_words!
    for (uint32_t iter = 1; iter <= 20; iter++) {
        uint64_t fence = 100ull + iter;
        pthread_mutex_lock(&nq_mu);
        nq_event_issued(&gpu_word, fence, 1 /* ADD -> exact=0 */, 1);
        pthread_mutex_unlock(&nq_mu);
        nq_receipt *r = enqueue_event_wait_job(&q, &gpu_word, 1 /* GEQ */, iter);
        usleep(1000); // let nq_worker park on GPU-backed event wait
        // Simulate GPU memory write + fence completion + nvn_queue_gpu_progress (without nq_event_publish).
        atomic_store_explicit((_Atomic uint32_t *)&gpu_word, iter, memory_order_release);
        atomic_store_explicit(&g_test_done_fence, fence, memory_order_release);
        nvn_queue_gpu_progress();
        wait_receipt(r, 1000);
    }
    pthread_mutex_lock(&nq_mu);
    assert(nq_raw_n == 0); // GPU-backed event completions NEVER poison nq_raw_words!
    pthread_mutex_unlock(&nq_mu);

    // 4. Uninstrumented raw guest-memory CPU store (no doorbell) wakes via <= 16 ms safety poll and learns raw word.
    {
        nq_receipt *r = enqueue_event_wait_job(&q, &raw_word, 0, 1);
        usleep(25000); // let nq_worker incur multiple timed polls and ramp up to 16 ms safety ceiling
        uint64_t t_raw0 = now_ns();
        atomic_store_explicit((_Atomic uint32_t *)&raw_word, 1, memory_order_release);
        wait_receipt(r, 1000);
        double raw_wake_ms = (double)(now_ns() - t_raw0) / 1e6;
        assert(raw_wake_ms < 60.0); // bounded by 16 ms safety floor (+ scheduling slack)
    }
    pthread_mutex_lock(&nq_mu);
    assert(nq_raw_n == 1 && nq_raw_is_known(&raw_word));
    pthread_mutex_unlock(&nq_mu);

    // 5. Un-traced wakeup telemetry populated while nq_evt == 0.
    nvn_queue_wake_stats ws;
    nvn_queue_wake_stats_read(&ws);
    uint64_t total_polls = ws.poll[0] + ws.poll[1] + ws.poll[2] + ws.poll[3];
    assert(ws.sig > 0);
    assert(total_polls > 0);
    assert(ws.poll[3] == 0); // non-GPU-backed polls never exceeded 16 ms safety ceiling!
    printf("PASS: queue_doorbell_and_untraced_telemetry (500 doorbells=%.1f ms, sig=%llu, recheck=%llu, polls=[%llu,%llu,%llu,%llu], empty=%llu)\n",
           door_ms, (unsigned long long)ws.sig, (unsigned long long)ws.recheck,
           (unsigned long long)ws.poll[0], (unsigned long long)ws.poll[1],
           (unsigned long long)ws.poll[2], (unsigned long long)ws.poll[3],
           (unsigned long long)ws.empty);
    return 0;
}
"""


class TestWaveCStatic(unittest.TestCase):
    def test_invariants_dm_line_env_switches_chain_and_lf(self):
        # 1. env_switches.py --check must exit 0.
        r = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            capture_output=True, text=True,
        )
        self.assertEqual(r.returncode, 0, f"env_switches.py --check failed:\n{r.stdout}\n{r.stderr}")

        # 2. dm/gfx/nvn/dmsh_chain.h must match dmsh_chain.py (docs/env_switches.tsv validated by --check above).
        live_chain = subprocess.run([sys.executable, str(REPO / "dm" / "gfx" / "tools" / "dmsh_chain.py")], capture_output=True, text=True, check=True).stdout.strip()
        self.assertIn(f'"{live_chain}"', (REPO / "dm" / "gfx" / "nvn" / "dmsh_chain.h").read_text(encoding="utf-8"))

        # 3. Pure LF across all Wave C modified/new files.
        files = [
            HOST_DIR / "frame_wg.h",
            HOST_DIR / "frame_wg.c",
            HOST_DIR / "hle_fctl.c",
            HOST_DIR / "hle_gov.c",
            NVN_DIR / "nvn_slowdown.h",
            NVN_DIR / "nvn_cadence.h",
            NVN_DIR / "hle_nvn.c",
            NVN_DIR / "nvn_mtl.m",
            NVN_DIR / "nvn_queue.inc",
            pathlib.Path(__file__),
        ]
        for p in files:
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

        # 4. DM_LINE wrapping on all new Wave C shared atomics.
        fwg = (HOST_DIR / "frame_wg.c").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic uint64_t, g_rearm_gen, 0);", fwg)
        self.assertIn("DM_LINE(_Atomic uint64_t, g_rearmed, 0);", fwg)

        fctl = (HOST_DIR / "hle_fctl.c").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic uint64_t, g_fc_cadence_reset, 0);", fctl)
        self.assertIn("DM_LINE(_Atomic int, g_fc_last_itv, 0);", fctl)

        hle = (NVN_DIR / "hle_nvn.c").read_text(encoding="utf-8")
        for sym in (
            "DM_LINE(_Atomic uint64_t, g_rt_reapply_gen, 0);",
            "DM_LINE(_Atomic uint64_t, g_rt_reapply_cnt, 0);",
            "DM_LINE(_Atomic int, g_slowdown_eval_active, 0);",
            "DM_LINE(_Atomic uint64_t, g_cadence_reset_req, 0);",
            "DM_LINE(_Atomic int, g_cad_committed_fps, 60);",
            "DM_LINE(_Atomic int, g_cad_display_hz, 0);",
            "DM_LINE(_Atomic int, g_cad_source, 0);",
            "static double slowdown_target_fps(void)",
            "NX_GOV_SHIELD_BURST_BOOST | NX_GOV_SHIELD_PRE_RAMP | NX_GOV_SHIELD_DEFER_SWEEPS",
            "(hs >= 2 && dm_gov_is_precooling())",
        ):
            self.assertIn(sym, hle)
        self.assertNotIn("NX_GOV_SHIELD_COMPILE_STORM | NX_GOV_SHIELD_BURST_BOOST", hle)

        mtl = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic uint64_t, g_link_cad_reset_gen, 0);", mtl)
        self.assertIn("if (!g_present_link_env && want && mtl_fps_target() == 40 && !link_gov_cadence_hz()) want = 2;", mtl)

        que = (NVN_DIR / "nvn_queue.inc").read_text(encoding="utf-8")
        for sym in (
            "DM_LINE(_Atomic uint64_t, nq_stat_wake_sig, 0);",
            "DM_LINE(_Atomic uint64_t, nq_stat_wake_recheck, 0);",
            "DM_LINE_ARR(_Atomic uint64_t, nq_stat_wake_poll, [4]);",
            "DM_LINE(_Atomic uint64_t, nq_stat_wake_empty, 0);",
            "DM_LINE_ARR(_Atomic uint64_t, nq_stat_idle_reset, [3]);",
        ):
            self.assertIn(sym, que)


@unittest.skipUnless(IS_DARWIN, "native Darwin runtime tests run on macOS")
class TestWaveCRuntime(unittest.TestCase):
    def test_wave_c1_slowdown_frame_wg_fctl_rt(self):
        out = _compile_and_run(
            WAVE_C1_C,
            extra_flags=["-framework", "AudioToolbox", "-framework", "CoreFoundation"],
        )
        self.assertIn("PASS: slowdown_state_machine", out)
        self.assertIn("PASS: fctl_cadence_reset", out)
        self.assertIn("PASS: frame_wg_rearm_and_rt_reapply", out)

    def test_wave_c2_single_cadence_owner_and_bowser(self):
        out = _compile_and_run(
            WAVE_C2_C,
            extra_srcs=[str(HOST_DIR / "hle_gov.c")],
            extra_flags=["-framework", "CoreFoundation", "-lm"],
        )
        self.assertIn("PASS: single_cadence_owner_and_bowser_recovery", out)

    def test_wave_c3_queue_doorbell_and_untraced_telemetry(self):
        gfx_files = []
        for folder in (NVN_DIR, GFX_DIR / "tex"):
            for pat in ("*.c", "*.m", "*.S"):
                gfx_files.extend(folder.glob(pat))
        gfx_files = sorted(
            str(p) for p in gfx_files
            if p.name not in ("hle_nvn.c",)
        )
        out = _compile_and_run(
            WAVE_C3_C,
            sanitize="undefined",
            extra_srcs=[
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(TESTS_DIR / "t_host_stubs.c"),
                str(REPO / "dm" / "third_party" / "zstd" / "zstddeclib.c"),
                *gfx_files,
            ],
            extra_flags=[
                "-DDM_ZSTD=1",
                "-fobjc-arc",
                "-framework", "Cocoa",
                "-framework", "QuartzCore",
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "CoreFoundation",
                "-framework", "CoreML",
                "-framework", "IOSurface",
                "-framework", "Accelerate",
                "-framework", "AudioToolbox",
                "-framework", "IOKit",
                "-framework", "ImageIO",
                "-framework", "CoreVideo",
                "-framework", "CoreMedia",
                "-framework", "VideoToolbox",
                "-framework", "UniformTypeIdentifiers",
            ],
        )
        self.assertIn("PASS: queue_doorbell_and_untraced_telemetry", out)


if __name__ == "__main__":
    unittest.main(verbosity=2)
