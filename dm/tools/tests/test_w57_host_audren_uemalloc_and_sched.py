#!/usr/bin/env python3
"""Wave 57 Track W57-2 verification suite:
- hle_audren.c & hle_audren_sv.c: dynamic Hitch-Shield / thermal / underrun audio buffer watermark
  and adaptive RT computation right-sizing
- hle_uemalloc.c: SMT V safe dm_uemalloc_trim (classes 6..11 only, never 0..5), per-thread lazy
  trim epoch, and rate-limited FMalloc::Trim across all 5 Unreal vtable layouts
- hle_thread.c: thermal/governor-scaled short_sleep_wfet & barrier_spin_wfet, batched TLS spin-waste
  telemetry, prod_hint_boost thermal/precool gate, adaptive background park_yield cap, and
  non-display UTILITY sleep_precise one-step routing (preserving sp_mode() == 0)
- hle_svc.c: strong dm_guest_file_trim_urgent(urgent) double-sweep punch & Hitch-Shield bounded
  deferral of periodic guest_file_thread sweep / mincore scan (preserving guest_file_sweep QoS)
- hle_bigstack.c: trim_epoch + trim_tier >= 2 MADV_FREE_REUSABLE of lower 448 KiB bigstack pages
- hle_fctl.c: hold new timed 30->60 probes under precooling or compile storm
- hle_oodle.c & hle_fs.c: streaming read telemetry to dm_gov_note_zstd_read

Runs static & hygiene contracts on all platforms and compiles + executes native Darwin arm64
verification harnesses on Apple Silicon.
"""

from __future__ import annotations

import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
HOST_TESTS_DIR = HOST_DIR / "tests"
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"

OWNED_C_FILES = (
    "dm/host/hle_audren.c",
    "dm/host/hle_audren_sv.c",
    "dm/host/hle_uemalloc.c",
    "dm/host/hle_thread.c",
    "dm/host/hle_svc.c",
    "dm/host/hle_bigstack.c",
    "dm/host/hle_fctl.c",
    "dm/host/hle_oodle.c",
    "dm/host/hle_fs.c",
)

OWNED_ALL_FILES = OWNED_C_FILES + (
    "dm/tools/tests/test_w57_host_audren_uemalloc_and_sched.py",
)


def _read_text(rel_path: str) -> str:
    return (REPO / rel_path).read_text(encoding="utf-8")


def _make_game_profile_dir(root: Path) -> Path:
    gdir = root / "gen_profile"
    gdir.mkdir(parents=True, exist_ok=True)
    hdr = gdir / "game_profile.h"
    if not hdr.exists():
        subprocess.run(
            [sys.executable, str(REPO / "dm" / "games" / "game.py"), "header", "01007EF00011E000", str(hdr)],
            check=True,
            capture_output=True,
            text=True,
        )
    return gdir


def _compile_and_run_c(
    name: str,
    code: str,
    extra_srcs: tuple[Path, ...] = (),
    extra_flags: tuple[str, ...] = (),
    extra_env: dict[str, str] | None = None,
) -> str:
    with tempfile.TemporaryDirectory(prefix=f"w57_t2_{name}_") as td:
        tdir = Path(td)
        gdir = _make_game_profile_dir(tdir)
        src_path = tdir / f"{name}.c"
        bin_path = tdir / name
        src_path.write_text(code, encoding="utf-8", newline="\n")
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Wno-unused-function",
            "-Werror=implicit-function-declaration",
            "-Werror=int-conversion",
            "-Werror=incompatible-function-pointer-types",
            f"-I{HOST_DIR}",
            f"-I{NVN_DIR}",
            f"-I{gdir}",
            str(src_path),
            *(str(p) for p in extra_srcs),
            *extra_flags,
            "-o",
            str(bin_path),
            "-lpthread",
        ]
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise AssertionError(
                f"clang failed for {name} (rc={res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        env = dict(os.environ)
        env["TMPDIR"] = str(tdir)
        if extra_env:
            env.update(extra_env)
        run = subprocess.run([str(bin_path)], env=env, capture_output=True, text=True, check=False, timeout=60)
        if run.returncode != 0:
            raise AssertionError(
                f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
            )
        return run.stdout


C_AUDREN_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "hle_audren.c"
#include <assert.h>
#include <stdio.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
__thread _Atomic int dm_host_work;
module_t *g_mod;
int g_nmod;
static uint64_t g_now_ns = 1000000000ull;

uint64_t now_ns(void) { return g_now_ns; }
void *guest_sym(const char *name) { (void)name; return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void objmap_put(const void *g, void *h) { (void)g; (void)h; }
void *objmap_del(const void *g) { (void)g; return NULL; }
void hle_bind_system_event(void *g, int ac) { (void)g; (void)ac; }
uint32_t hle_dup_readable_handle(uint32_t h) { return h; }
uint64_t hle_system_event_binding(void *g) { (void)g; return 0; }
int hle_signal_system_event_binding(uint64_t b) { (void)b; return 0; }
int dm_audio_route(void) { return 2; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t ss) { (void)fn; (void)arg; (void)prio; (void)ss; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open_sink(void) { return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
uint32_t dm_audio_io_frames(void) { return 0; }

int main(void) {
    uint32_t last_au = 0;
    uint64_t boost_until = 0;

    // Steady baseline: active=0, thermal=0, no underrun -> base_inf (4)
    assert(audren_target_inflight(4, &last_au, &boost_until, 1000000000ull) == 4);
    assert(boost_until == 0);

    // Hitch shield active -> base_inf + 2 = 6
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_BURST_BOOST);
    assert(audren_target_inflight(4, &last_au, &boost_until, 1000000000ull) == 6);
    assert(audren_target_inflight(7, &last_au, &boost_until, 1000000000ull) == NBUF);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    assert(audren_target_inflight(4, &last_au, &boost_until, 1000000000ull) == 4);

    // Thermal >= 2 -> base_inf + 2 = 6
    atomic_store(&dm_thermal_level_line_.v, 2);
    assert(audren_target_inflight(4, &last_au, &boost_until, 1000000000ull) == 6);
    atomic_store(&dm_thermal_level_line_.v, 0);
    assert(audren_target_inflight(4, &last_au, &boost_until, 1000000000ull) == 4);

    // Audio underrun -> +2 for 2 seconds, then drops back to base_inf
    dm_gov_note_audio_underrun();
    assert(audren_target_inflight(4, &last_au, &boost_until, 2000000000ull) == 6);
    assert(last_au == 1u && boost_until == 4000000000ull);
    assert(audren_target_inflight(4, &last_au, &boost_until, 3999999999ull) == 6);
    assert(audren_target_inflight(4, &last_au, &boost_until, 4000000000ull) == 4);

    // Adaptive RT computation right-sizing
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    assert(audren_rt_comp_ns(50000ull) == 250000ull);     // 225 us -> clamped to 250 us
    assert(audren_rt_comp_ns(120000ull) == 400000ull);    // 300 us + 100 us = 400 us
    assert(audren_rt_comp_ns(500000ull) == 1000000ull);   // 1350 us -> clamped to 1000 us
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.rt_budget_delta_pct, -15);
    assert(audren_rt_comp_ns(200000ull) == 600000ull);
    puts("PASS: audren_w57");
    return 0;
}
"""

C_AUDREN_SV_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "hle_audren_sv.c"
#include <assert.h>
#include <stdio.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
__thread _Atomic int dm_host_work;
uint32_t hle_new_event(uint32_t *w) { if (w) *w = 1; return 2; }
uint32_t hle_dup_readable_handle(uint32_t h) { return h; }
int hle_signal_event_handle(uint32_t w) { (void)w; return 1; }
uint32_t sf_session(const char *n, sf_answer a, void *c, void (*cl)(void *)) { (void)n; (void)a; (void)c; (void)cl; return 1; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t ss) { (void)fn; (void)arg; (void)prio; (void)ss; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open(int ch) { (void)ch; return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t rev) { (void)p; (void)rev; return 0x10000; }

int main(void) {
    assert(NBUF == 6);
    assert(sv_target_inflight() == 4);
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_COMPILE_STORM);
    assert(sv_target_inflight() == 6);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    assert(sv_target_inflight() == 4);
    atomic_store(&dm_thermal_level_line_.v, 2);
    assert(sv_target_inflight() == 6);
    puts("PASS: audren_sv_w57");
    return 0;
}
"""

C_UEMALLOC_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "hle_uemalloc.c"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

module_t *g_mod;
int g_nmod;
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
int gate_obs_present(int id) { (void)id; return 0; }
void gate_obs_set(int id, void (*cb)(uint64_t *, int)) { (void)id; (void)cb; }

static _Atomic int g_worker_ready;
static _Atomic int g_trim_done;
static _Atomic int g_worker_ok;

static void *worker_trim_fn(void *arg) {
    (void)arg;
    uint8_t *small_blk = m_Malloc(NULL, 256, 0);
    uint8_t *large_blk = m_Malloc(NULL, 8192, 0);
    memset(small_blk, 0x5A, 256);
    memset(large_blk, 0x3C, 8192);
    m_Free(NULL, small_blk);
    m_Free(NULL, large_blk);
    ue_tls_t *s = ue_tls();
    int small_idx = -1, large_idx = -1;
    for (int i = 0; i < k_freed_ring[6].off; i++) if (s->late[i].p == small_blk) small_idx = i;
    for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++) if (s->late[i].p == large_blk) large_idx = i;
    assert(small_idx >= 0 && large_idx >= 0);

    atomic_store_explicit(&g_worker_ready, 1, memory_order_release);
    while (!atomic_load_explicit(&g_trim_done, memory_order_acquire)) sched_yield();

    // Next allocation lazily drains classes 6..11 while keeping classes 0..5 untouched
    void *probe = m_Malloc(NULL, 64, 0);
    int large_left = 0;
    for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++) if (s->late[i].p) large_left++;
    int small_intact = (s->late[small_idx].p == small_blk);
    for (int i = 0; i < 256 && small_intact; i++) if (small_blk[i] != 0x5A) small_intact = 0;
    m_Free(NULL, probe);
    atomic_store_explicit(&g_worker_ok, (large_left == 0 && small_intact) ? 1 : 0, memory_order_release);
    return NULL;
}

int main(void) {
    // Verify k_lay trim slots across all 5 UE layouts
    assert(k_lay[UE5].trim == 13);
    assert(k_lay[UE4_27].trim == 10);
    assert(k_lay[UE5_6].trim == 15);
    assert(k_lay[UE3].trim == 22);
    assert(k_lay[UE4_27_ASYNC_TRIM].trim == 12);
    for (int L = 0; L < 5; L++) {
        for (int j = 0; j < 6; j++) assert(k_lay[L].nothing[j] != k_lay[L].trim);
    }

    // 1. Fast mode (g_fast = 1): SMT V small blocks (<=512 B) preserved, large (>=1 KiB) drained
    setenv("DM_UE_HEAP_FAST", "1", 1);
    g_zone = malloc_create_zone(0, 0);
    assert(g_zone != NULL);
    zone_ready();
    assert(g_fast == 1);

    uint8_t *s1 = m_Malloc(NULL, 32, 0);
    uint8_t *s2 = m_Malloc(NULL, 200, 0);
    uint8_t *s3 = m_Malloc(NULL, 512, 0);
    uint8_t *l1 = m_Malloc(NULL, 1024, 0);
    uint8_t *l2 = m_Malloc(NULL, 4096, 0);
    uint8_t *l3 = m_Malloc(NULL, 16384, 0);
    memset(s1, 0xA1, 32);
    memset(s2, 0xA2, 200);
    memset(s3, 0xA3, 512);
    m_Free(NULL, s1); m_Free(NULL, s2); m_Free(NULL, s3);
    m_Free(NULL, l1); m_Free(NULL, l2); m_Free(NULL, l3);

    int64_t before = used_now();
    dm_uemalloc_trim(1);
    int64_t after = used_now();
    assert(after < before);

    ue_tls_t *s = ue_tls();
    for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++) assert(s->late[i].p == NULL);
    for (int i = 0; i < 32; i++) assert(s1[i] == 0xA1);
    for (int i = 0; i < 200; i++) assert(s2[i] == 0xA2);
    for (int i = 0; i < 512; i++) assert(s3[i] == 0xA3);

    // 2. Cross-thread lazy trim
    pthread_t wt;
    assert(pthread_create(&wt, NULL, worker_trim_fn, NULL) == 0);
    while (!atomic_load_explicit(&g_worker_ready, memory_order_acquire)) sched_yield();
    dm_uemalloc_trim(1);
    atomic_store_explicit(&g_trim_done, 1, memory_order_release);
    assert(pthread_join(wt, NULL) == 0);
    assert(atomic_load(&g_worker_ok) == 1);

    // 3. m_Trim gating & 2 s rate limit
    atomic_store(&g_ue_trim_ns, 0ull);
    uint32_t gen0 = atomic_load(&g_ue_trim_gen);
    dm_gov_note_memory_mb(4000u, 1000u);
    m_Trim(NULL, 0);   // avail >= 2250 and trim_thread_caches == 0 -> no trim
    assert(atomic_load(&g_ue_trim_gen) == gen0);
    dm_gov_note_memory_mb(2000u, 1000u);
    m_Trim(NULL, 0);   // avail < 2250 -> trims once
    assert(atomic_load(&g_ue_trim_gen) == gen0 + 1u);
    m_Trim(NULL, 1);   // within 2 s -> rate limited
    assert(atomic_load(&g_ue_trim_gen) == gen0 + 1u);
    atomic_store(&g_ue_trim_ns, 0ull);
    m_Trim(NULL, 0x101);   // low byte non-zero -> trims
    assert(atomic_load(&g_ue_trim_gen) == gen0 + 2u);

    late_flush();
    assert(used_now() == 0);
    malloc_destroy_zone(g_zone);

    // 4. Slow mode (g_fast = 0): SMT V small blocks (<=512 B) kept, large (>512 B) freed
    g_zone = malloc_create_zone(0, 0);
    assert(g_zone != NULL);
    g_fast = 0;
    uint8_t *sm = m_Malloc(NULL, 128, 0);
    uint8_t *lg = m_Malloc(NULL, 4096, 0);
    memset(sm, 0xB7, 128);
    m_Free(NULL, sm);
    m_Free(NULL, lg);
    dm_uemalloc_trim(1);
    int found_sm = 0, found_lg = 0;
    for (int i = 0; i < LATE_N; i++) {
        void *p = atomic_load(&g_late[i]);
        if (p == sm) found_sm = 1;
        if (p == lg) found_lg = 1;
    }
    assert(found_sm == 1 && found_lg == 0);
    for (int i = 0; i < 128; i++) assert(sm[i] == 0xB7);
    late_flush();
    assert(used_now() == 0);
    malloc_destroy_zone(g_zone);

    puts("PASS: uemalloc_w57");
    return 0;
}
"""

C_THREAD_SCHED_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "hle_thread.c"
#include <assert.h>
#include <stdio.h>

int main(void) {
    svc_thread_main_init();
    thr_t *me = thr_self();
    assert(me != NULL);

    // Guardrail: sp_mode() == 0 when DM_SLEEP_STEP is unset
    unsetenv("DM_SLEEP_STEP");
    assert(sp_mode() == 0);

    // 1. thr_note_spin_waste batching at 65536 ns
    t_spin_waste_ns = 0;
    atomic_store(&dm_gov_telem_line_.spin_waste_us, 0u);
    thr_note_spin_waste(30000ull);
    assert(atomic_load(&dm_gov_telem_line_.spin_waste_us) == 0u);
    thr_note_spin_waste(40000ull);   // total 70000 ns >= 65536 -> flushes 70 us
    assert(atomic_load(&dm_gov_telem_line_.spin_waste_us) == 70u);
    assert(t_spin_waste_ns == 0u);

    // 2. park_cap_ns_for scaling (foreground stays 50 us; bg scales 50..150 us; custom cap honored)
    atomic_store(&g_pk_cap, 50000ull);
    atomic_store(&g_pk_cap_custom, 0);
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    me->pk_bg = 1;
    assert(park_cap_ns_for(me) == 50000ull);

    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 0);
    me->pk_bg = 0;   // foreground prio <= 47 stays at exact 50 us
    assert(park_cap_ns_for(me) == 50000ull);

    me->pk_bg = 1;
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 256);
    assert(park_cap_ns_for(me) == 50000ull);
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 128);
    assert(park_cap_ns_for(me) == 100000ull);
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 0);
    assert(park_cap_ns_for(me) == 150000ull);

    atomic_store(&g_pk_cap, 80000ull);
    atomic_store(&g_pk_cap_custom, 1);
    assert(park_cap_ns_for(me) == 80000ull);
    atomic_store(&g_pk_cap, 50000ull);
    atomic_store(&g_pk_cap_custom, 0);

    // 3. short_sleep_wfet / barrier_spin_wfet return 0 when thermal >= 2 or spin_q8 == 0
    atomic_store(&g_ys_mode, 1);
    atomic_store(&g_yield_wfet, 1);
    me->ys_n = 4;
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 0);
    assert(short_sleep_wfet(me, 5000) == 0);
    assert(barrier_spin_wfet(me) == 0);
    atomic_store(&dm_gov_ctrl_line_.spin_q8, 256);
    atomic_store(&dm_thermal_level_line_.v, 2);
    assert(short_sleep_wfet(me, 5000) == 0);
    assert(barrier_spin_wfet(me) == 0);
    atomic_store(&dm_thermal_level_line_.v, 0);

    // 4. sleep_precise: non-display UTILITY (qos_rel == 0) routes through sp_one only when
    //    active && (thermal >= 1 || precooling); display/hi_qos stays on loop.
    g_qos_map = 1;
    t_sp_loop = 0;
    me->qos = (uint32_t)QOS_CLASS_UTILITY;
    me->qos_rel = 0;
    uint64_t o0 = atomic_load(&g_sp_one_calls);
    atomic_store(&dm_gov_ctrl_line_.active, 0u);
    atomic_store(&dm_thermal_level_line_.v, 0);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    sleep_precise(now_ns() + 300000ull);
    assert(atomic_load(&g_sp_one_calls) == o0);

    // Active + precooling (drs_target_delta_pm <= -25) -> routes through sp_one
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    sleep_precise(now_ns() + 300000ull);
    assert(atomic_load(&g_sp_one_calls) == o0 + 1u);

    // Active + hi_qos (USER_INTERACTIVE) -> stays on loop (never routed through sp_one)
    me->qos = (uint32_t)QOS_CLASS_USER_INTERACTIVE;
    sleep_precise(now_ns() + 300000ull);
    assert(atomic_load(&g_sp_one_calls) == o0 + 1u);
    assert(sp_mode() == 0);

    puts("PASS: thread_sched_w57");
    return 0;
}
"""

C_SVC_BIGSTACK_FCTL_OODLE_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#define DM_LOG_IMPL 1
#include "dm_gov.h"
#include "hle_fctl.c"
#include <assert.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>

void dm_log(const char *fmt, ...) { (void)fmt; }
static uint64_t t_now = 1000000000ull, t_frame;
uint64_t now_ns(void) { return t_now; }
uint64_t guest_tick_hz(void) { return 31250000ull; }
uint64_t dm_nvn_frame_count(void) { return t_frame; }
int dm_thermal_now(void) { return 0; }
int dm_low_power_now(void) { return 0; }
static void (*g_cb)(uint64_t *, int);
void gate_obs_set(int id, void (*fn)(uint64_t *regs, int param)) { (void)id; g_cb = fn; }

typedef struct { int32_t imin, imax; float margin; int32_t up_n, down_n; uint8_t pad[0x40 - 0x14]; int32_t cur; } ctl_block;
static const double TPV = 31250000.0 / 60.0;

static double hit(ctl_block *c, double vsyncs) {
    uint64_t r[32] = {0};
    r[20] = (uint64_t)(uintptr_t)c;
    r[8] = (uint64_t)llround(vsyncs * TPV);
    r[9] = 0x100;
    t_now += (uint64_t)(c->cur * 1e9 / 60.0);
    t_frame++;
    g_cb(r, 0);
    return (int64_t)r[8] / TPV;
}

int main(void) {
    ctl_block c = {.imin = 1, .imax = 3, .margin = -0.2f, .up_n = 2, .down_n = 6, .cur = 2};

    // Compile storm holds new timed 30->60 probes
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_COMPILE_STORM);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    for (int i = 0; i < 60; i++) (void)hit(&c, 1.3);
    assert(g_fc.probes == 0);

    // Precooling also holds new timed 30->60 probes
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    for (int i = 0; i < 60; i++) (void)hit(&c, 1.3);
    assert(g_fc.probes == 0);

    // Clearing both lets the timed probe fire immediately
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    (void)hit(&c, 1.3);
    assert(g_fc.probes == 1);

    puts("PASS: fctl_w57");
    return 0;
}
"""

C_SVC_URGENT_HARNESS = r"""
#define NX_DM_GOV_STRONG 1
#define DM_GAME_MEM_MAP_LIMIT 0
#include "dm_gov.h"
#include "dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static int test_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg);
#define pthread_create test_pthread_create
#include "hle_svc.c"
#undef pthread_create

static void *noop_gf(void *arg) { (void)arg; return NULL; }
static int test_pthread_create(pthread_t *t, const pthread_attr_t *a, void *(*fn)(void *), void *arg) {
    if (fn == guest_file_thread) return pthread_create(t, a, noop_gf, NULL);
    return pthread_create(t, a, fn, arg);
}

static module_t g_mods[2];
module_t *g_mod = g_mods;
int g_nmod;
struct dm_flags g_flag;
void hlecount_svc(int num) { (void)num; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }
void guest_clock_read_wait(void) {}
uint64_t guest_ns(void) { return 0; }
uint64_t guest_ticks(void) { return 0; }
uint64_t dm_entropy64(void) { return 0; }
int dm_sdk_ounce(void) { return 0; }
int thr_limit_used(void) { return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void dm_guest_write_prepare(void *addr, size_t size) { (void)addr; (void)size; }

static uint64_t svc_call(unsigned svc, uint64_t x0, uint64_t x1, uint64_t x2) {
    uint64_t r[31] = {x0, x1, x2};
    svc_dispatch(svc, r, 0);
    return r[0];
}

int main(void) {
    setenv("DM_ALIAS_SIZE", "0x10000000", 1);
    setenv("DM_GUEST_FILE", "1", 1);
    setenv("DM_GUEST_FILE_MIN_FREE", "0", 1);

    // 1. Deferral helper checks
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_DEFER_SWEEPS);
    assert(guest_file_should_defer(0, 0) == 1);
    assert(guest_file_should_defer(0, 1) == 1);
    assert(guest_file_should_defer(0, 2) == 0);   // bounded at 2 s
    assert(guest_file_should_defer(1, 0) == 0);   // never defers when disk tight

    // 2. Urgent trim immediately ages and punches newly unmapped alias pages in one call
    uint64_t r[31] = {0, I_AliasAddr};
    svc_dispatch(0x29, r, 0);
    assert(r[0] == 0);
    uintptr_t alias = (uintptr_t)r[1];
    size_t span = 4u << 20;
    assert(svc_call(0x2c, alias, span, 0) == 0);
    memset((void *)alias, 0x77, span);
    assert(svc_call(0x2d, alias, span, 0) == 0);

    uint64_t p_urgent = dm_guest_file_trim_urgent(1);
    assert(p_urgent == span);

    // Non-urgent dm_guest_file_trim_urgent(0) only ages on pass 1
    assert(svc_call(0x2c, alias, span, 0) == 0);
    memset((void *)alias, 0x88, span);
    assert(svc_call(0x2d, alias, span, 0) == 0);
    assert(dm_guest_file_trim_urgent(0) == 0);
    assert(dm_guest_file_trim_urgent(0) == span);

    puts("PASS: svc_urgent_w57");
    return 0;
}
"""


class TestW57HostStaticContracts(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for rel in OWNED_ALL_FILES:
            raw = (REPO / rel).read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"{rel} contains CR bytes")

    def test_zero_new_dm_switches(self) -> None:
        res = subprocess.run(
            ["git", "-C", str(REPO), "diff", "--unified=0", "--", *OWNED_C_FILES],
            capture_output=True,
            text=True,
            check=False,
        )
        if res.returncode != 0:
            self.skipTest("git diff unavailable")
        added_removed_env = []
        for line in res.stdout.splitlines():
            if not line or line.startswith(("+++", "---")):
                continue
            if line[0] in ("+", "-"):
                for m in re.findall(r'getenv\s*\(\s*"(DM_[A-Z0-9_]+)"\s*\)', line):
                    added_removed_env.append((line[0], m))
        # Verify balanced (zero net added/removed DM_* getenv lookups)
        added = sorted(m for sign, m in added_removed_env if sign == "+")
        removed = sorted(m for sign, m in added_removed_env if sign == "-")
        self.assertEqual(added, removed, f"DM_* switches changed: +{added} -{removed}")

    def test_128b_cache_line_isolation_for_new_globals(self) -> None:
        ue_src = _read_text("dm/host/hle_uemalloc.c")
        self.assertRegex(ue_src, r"DM_LINE\s*\(\s*_Atomic\s+uint32_t\s*,\s*g_ue_trim_gen\s*\)")
        self.assertRegex(ue_src, r"DM_LINE\s*\(\s*_Atomic\s+uint64_t\s*,\s*g_ue_trim_ns\s*\)")

        thr_src = _read_text("dm/host/hle_thread.c")
        self.assertRegex(thr_src, r"DM_LINE\s*\(\s*_Atomic\s+int\s*,\s*g_pk_cap_custom\s*\)")

    def test_audren_and_audren_sv_contracts(self) -> None:
        ar = _read_text("dm/host/hle_audren.c")
        self.assertIn('#include "dm_gov.h"', ar)
        self.assertIn("2000000000ull", ar)
        self.assertIn("dm_gov_shield_flags()", ar)
        self.assertIn("dm_thermal_fast() >= 2", ar)
        self.assertIn("base_inf + 2 <= NBUF", ar)
        self.assertIn("rt_budget_delta_pct", ar)
        self.assertIn("250000ull", ar)
        self.assertIn("600000ull", ar)
        self.assertIn("1000000ull", ar)
        self.assertIn("THREAD_TIME_CONSTRAINT_POLICY", ar)

        sv = _read_text("dm/host/hle_audren_sv.c")
        self.assertIn('#include "dm_gov.h"', sv)
        self.assertIn("NBUF = 6", sv)
        self.assertIn("dm_gov_shield_flags()", sv)
        self.assertIn("dm_thermal_fast() >= 2", sv)

    def test_uemalloc_smtv_safety_and_trim_vtable(self) -> None:
        src = _read_text("dm/host/hle_uemalloc.c")
        self.assertIn('#include "dm_gov.h"', src)
        self.assertIn("uint32_t trim_gen;", src)
        self.assertIn("k_freed_ring[6].off", src)
        self.assertIn("void dm_uemalloc_trim(int level)", src)
        self.assertIn("malloc_zone_pressure_relief(g_zone, 0)", src)
        self.assertIn("slots[k_lay[L].trim] = (void *)m_Trim;", src)
        self.assertIn("2250u", src)
        self.assertIn("2000000000ull", src)
        # Ensure strong override wrapper around dm_gov.h weak declaration
        self.assertIn("#define dm_uemalloc_trim dm_uemalloc_trim_weak_decl_", src)
        # Ensure ue_tls_trim_large NEVER touches classes 0..5
        m = re.search(r"static void ue_tls_trim_large\([^)]*\)\s*\{(.*?)\n\}", src, re.S)
        assert m is not None
        body = m.group(1)
        self.assertIn("for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++)", body)
        self.assertNotIn("for (int i = 0;", body)

    def test_thread_guardrails_and_adaptations(self) -> None:
        src = _read_text("dm/host/hle_thread.c")
        # sp_mode() untouched
        self.assertIn("static int sp_mode(void) { static pthread_once_t once = PTHREAD_ONCE_INIT; pthread_once(&once, sp_mode_init); return g_sp_mode; }", src)
        self.assertIn("dm_spin_scale_thermal(SHORT_WFET_CAP_NS)", src)
        self.assertIn("dm_spin_scale_thermal(BARRIER_WFET_NS)", src)
        self.assertIn("static _Thread_local uint32_t t_spin_waste_ns;", src)
        self.assertIn("dm_gov_note_spin_waste_us", src)
        self.assertIn("if (dm_thermal_fast() >= 2 || dm_gov_is_precooling()) return;", src)
        self.assertIn("park_cap_ns_for(me)", src)
        self.assertIn("mode == 0 && !hi_qos && (dm_gov_is_precooling() || (dm_thermal_fast() >= 1 && dm_gov_is_active()))", src)

    def test_svc_bigstack_fctl_oodle_fs_contracts(self) -> None:
        svc = _read_text("dm/host/hle_svc.c")
        self.assertIn('#include "dm_gov.h"', svc)
        self.assertIn("#define dm_guest_file_trim_urgent dm_guest_file_trim_urgent_weak_decl_", svc)
        self.assertIn("uint64_t dm_guest_file_trim_urgent(int urgent)", svc)
        self.assertIn("dm_gov_shield_defer_sweeps()", svc)
        # guest_file_sweep QoS boost/restore intact
        self.assertIn("QOS_CLASS_USER_INITIATED", svc)
        self.assertIn("if (boost_qos) (void)pthread_set_qos_class_self_np(prev_qos, prev_rel);", svc)

        bs = _read_text("dm/host/hle_bigstack.c")
        self.assertIn('#include "dm_gov.h"', bs)
        self.assertIn("static _Thread_local uint32_t t_bs_trim_ep;", bs)
        self.assertIn("MADV_FREE_REUSABLE", bs)
        self.assertIn("BS_SIZE - 65536u", bs)

        fctl = _read_text("dm/host/hle_fctl.c")
        self.assertIn('#include "dm_gov.h"', fctl)
        self.assertIn("dm_gov_is_precooling()", fctl)
        self.assertIn("NX_GOV_SHIELD_COMPILE_STORM", fctl)

        oodle = _read_text("dm/host/hle_oodle.c")
        self.assertIn('#include "dm_gov.h"', oodle)
        self.assertIn("got >= (256 << 10)", oodle)
        self.assertIn("dm_gov_note_zstd_read((uint64_t)got)", oodle)

        fs = _read_text("dm/host/hle_fs.c")
        self.assertIn('#include "dm_gov.h"', fs)
        self.assertIn("256u << 10", fs)
        self.assertIn("dm_gov_note_zstd_read((uint64_t)r)", fs)


@unittest.skipUnless(IS_DARWIN_ARM64, "Native Darwin arm64 runtime harnesses run on Apple Silicon")
class TestW57HostDarwinRuntime(unittest.TestCase):
    def test_audren_dynamic_watermark_and_rt_comp(self) -> None:
        out = _compile_and_run_c("audren_w57", C_AUDREN_HARNESS)
        self.assertIn("PASS: audren_w57", out)

    def test_audren_sv_dynamic_watermark(self) -> None:
        out = _compile_and_run_c("audren_sv_w57", C_AUDREN_SV_HARNESS)
        self.assertIn("PASS: audren_sv_w57", out)

    def test_uemalloc_smtv_safe_trim_and_vtable(self) -> None:
        out = _compile_and_run_c("uemalloc_w57", C_UEMALLOC_HARNESS)
        self.assertIn("PASS: uemalloc_w57", out)

    def test_thread_scheduler_adaptations(self) -> None:
        out = _compile_and_run_c(
            "thread_sched_w57",
            C_THREAD_SCHED_HARNESS,
            extra_srcs=(HOST_TESTS_DIR / "t_condvar_stub.c",),
        )
        self.assertIn("PASS: thread_sched_w57", out)

    def test_fctl_precool_and_compile_storm_hold(self) -> None:
        out = _compile_and_run_c("fctl_w57", C_SVC_BIGSTACK_FCTL_OODLE_HARNESS)
        self.assertIn("PASS: fctl_w57", out)

    def test_svc_urgent_trim_and_deferral(self) -> None:
        out = _compile_and_run_c(
            "svc_urgent_w57",
            C_SVC_URGENT_HARNESS,
            extra_flags=("-framework", "CoreFoundation"),
        )
        self.assertIn("PASS: svc_urgent_w57", out)


if __name__ == "__main__":
    unittest.main()
