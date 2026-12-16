"""Wave 54 Track 1 (W54-1) verification suite:
  1. 128 B cache-line isolated lock-free control & telemetry ABI (dm_gov.h) and zero-init passthrough.
  2. Safety-shielded ANE / Core AI Hyper-Governor runtime (hle_gov.c):
     - Zero-Hz cold-bypass sleep after 8 cool ticks & 1-tick instant wakeup.
     - Hard thermal (th=1/2/3), Jetsam (< 1228 MB), and low_power ceilings dominating adversarial proposals.
     - Asymmetric DRS slew-rate clamps, NaN/Inf sanitization, and proactive >= 5 s memory trim.
     - Online per-title regularized RLS residual head, instant rollback shield + 16-tick pause,
       and < 256 B CRC32-verified per-title persistence + corruption/hash-mismatch rejection.
     - 4-thread x 5000 concurrent lock-free reader/writer stress & line128 isolation audit.
  3. Host actuator wiring in dm_spin.h and hle_thread.c.
"""
from pathlib import Path
import importlib.util
import platform
import re
import subprocess
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"
DM_SPIN_H = HOST / "dm_spin.h"
HLE_THREAD_C = HOST / "hle_thread.c"
LINE128_PY = HOST / "tests" / "line128.py"
THIS_TEST = Path(__file__).resolve()

IS_DARWIN = platform.system() == "Darwin"
STRICT_C11_FLAGS = (
    "-std=gnu11",
    "-O2",
    "-g",
    "-Wall",
    "-Wextra",
    "-Werror",
    "-Werror=implicit-function-declaration",
    "-Werror=int-conversion",
    "-Werror=incompatible-function-pointer-types",
)


def _run_c(tmp: Path, name: str, code: str, extra_srcs=(), extra_flags=(), env=None):
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_text(code, encoding="utf-8", newline="\n")
    cmd = [
        "clang",
        *STRICT_C11_FLAGS,
        f"-I{HOST}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={r.returncode}):\n"
            f"CMD: {' '.join(cmd)}\nSTDOUT:\n{r.stdout}\nSTDERR:\n{r.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60, env=env)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout, exe


class TestW54StaticInvariants(unittest.TestCase):
    OWNED_FILES = (
        DM_GOV_H,
        HLE_GOV_C,
        DM_SPIN_H,
        HLE_THREAD_C,
        THIS_TEST,
    )

    def test_pure_lf_across_all_5_owned_files(self):
        for p in self.OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

    def test_zero_new_dm_env_switches(self):
        pat = re.compile(r'"DM_[A-Z0-9_]+"')
        for p in (DM_GOV_H, HLE_GOV_C):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p}: {hits}")

    def test_static_asserts_and_abi_contracts(self):
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        self.assertIn("_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128", gov_h)
        self.assertIn("_Static_assert(sizeof(dm_gov_telem_line_t) == 128", gov_h)
        self.assertIn("_Alignas(128) dm_gov_ctrl_line_t dm_gov_ctrl_line_", gov_h)
        self.assertIn("_Alignas(128) dm_gov_telem_line_t dm_gov_telem_line_", gov_h)

        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        self.assertIn("#define NX_DM_GOV_STRONG 1", gov_c)
        self.assertIn('#include "dm_gov.h"', gov_c)
        self.assertIn("_Static_assert(sizeof(gov_cache_blob_t) < 256", gov_c)
        self.assertIn("extern void dm_fs_memory_pressure(int level) __attribute__((weak));", gov_c)
        self.assertIn("extern uint64_t dm_guest_file_trim(void) __attribute__((weak));", gov_c)
        self.assertIn("dispatch_get_global_queue(QOS_CLASS_UTILITY, 0)", gov_c)

    def test_line128_audit_shared_zero_unpadded_globals(self):
        spec = importlib.util.spec_from_file_location("line128_mod", LINE128_PY)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        files = [DM_GOV_H, HLE_GOV_C]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals found: {unpadded}")

    def test_host_wiring_contracts(self):
        spin = DM_SPIN_H.read_text(encoding="utf-8")
        self.assertIn('#include "dm_gov.h"', spin)
        self.assertIn("return dm_gov_spin_scale_ns(ns, dm_thermal_fast());", spin)

        thr = HLE_THREAD_C.read_text(encoding="utf-8")
        self.assertIn('#include "dm_gov.h"', thr)
        self.assertIn(
            "uint64_t rescue_ns = dm_gov_rescue_ns(dm_thermal_fast(), BARRIER_RESCUE_NS, BARRIER_RESCUE_HOT_NS);",
            thr,
        )


@unittest.skipUnless(IS_DARWIN, "native Darwin C11 harness runs on macOS")
class TestW54NativeDarwin(unittest.TestCase):
    def test_weak_zero_init_passthrough_without_hle_gov(self):
        code = r'''
#include <assert.h>
#include <stdio.h>
#include <stdint.h>
#include "dm_gov.h"
#include "dm_spin.h"

_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "ctrl line must be 128 B");
_Static_assert(sizeof(dm_gov_telem_line_t) == 128, "telem line must be 128 B");

int main(void) {
    assert(dm_gov_is_active() == 0);
    assert(atomic_load_explicit(&dm_gov_ctrl_line_.seq, memory_order_relaxed) == 0u);
    assert(atomic_load_explicit(&dm_gov_ctrl_line_.cold_sleep, memory_order_relaxed) == 0u);

    // Telemetry publishers must be safe no-ops/relaxed writes without hle_gov.c linked.
    dm_gov_note_present_margin_us(2500, 1);
    dm_gov_note_memory_mb(3000, 1200);
    dm_gov_note_fg_ane(10, 0);
    dm_gov_note_ah_ane(1);
    dm_gov_note_tex_ane(2);

    // 1. dm_gov_spin_scale_ns + dm_spin_scale_thermal exact Wave 53 baseline.
    assert(dm_gov_spin_scale_ns(16000, 0) == 16000);
    assert(dm_gov_spin_scale_ns(16000, 1) == 4000);
    assert(dm_gov_spin_scale_ns(16000, 2) == 0);
    assert(dm_gov_spin_scale_ns(16000, 3) == 0);
    assert(dm_spin_scale_thermal(16000) == 16000);

    // 2. dm_gov_rescue_ns exact Wave 53 baseline.
    assert(dm_gov_rescue_ns(0, 1500000, 4000000) == 1500000);
    assert(dm_gov_rescue_ns(1, 1500000, 4000000) == 1500000);
    assert(dm_gov_rescue_ns(2, 1500000, 4000000) == 4000000);
    assert(dm_gov_rescue_ns(3, 1500000, 4000000) == 4000000);

    // 3. dm_gov_poll_ns exact Wave 53 baseline.
    assert(dm_gov_poll_ns(0, 3000) == 3000);
    assert(dm_gov_poll_ns(1, 3000) == 0);
    assert(dm_gov_poll_ns(2, 3000) == 0);

    // 4. dm_gov_rec_free_cap exact Wave 53 baseline.
    assert(dm_gov_rec_free_cap(64) == 64);

    // 5. dm_gov_rt_budget_pct exact Wave 53 baseline.
    assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);
    assert(dm_gov_rt_budget_pct(145, 2, 0, 2) == 145);
    assert(dm_gov_rt_budget_pct(145, 12, 0, 0) == 145);

    // 6. dm_gov_drs_target_pm exact Wave 53 baseline.
    assert(dm_gov_drs_target_pm(750, 0) == 750);
    assert(dm_gov_drs_target_pm(750, 1) == 750);

    // 7. dm_gov_rail_flags exact Wave 53 baseline.
    assert(dm_gov_rail_flags() == 0u);

    puts("PASS: weak_zero_init_passthrough");
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            out, _ = _run_c(Path(td), "t_w54_passthrough", code)
            self.assertIn("PASS: weak_zero_init_passthrough", out)

    def test_safety_shield_cold_bypass_rls_persistence_and_stress(self):
        code = r'''
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "dm_gov.h"

_Static_assert(sizeof(dm_gov_ctrl_line_t) == 128, "ctrl line must be 128 B");
_Static_assert(sizeof(dm_gov_telem_line_t) == 128, "telem line must be 128 B");

// Mock ANE / trim / pkg_hash hooks (strong definitions override weak refs in hle_gov.c).
static _Atomic int g_ane_submits = 0;
static _Atomic int g_ane_mode = 0; // 0 = disabled (analytical fallback), 1 = adversarial max-aggressive
static _Atomic uint32_t g_ane_seq = 0;
static _Atomic uint32_t g_pkg_hash = 0xCAFEBABEu;
static _Atomic int g_mtl_trim_calls = 0;
static _Atomic int g_mtl_trim_last = 0;
static _Atomic int g_fs_trim_calls = 0;
static _Atomic int g_guest_file_trim_calls = 0;

int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    assert(in_bc1s_f16 != NULL);
    atomic_fetch_add(&g_ane_submits, 1);
    if (atomic_load(&g_ane_mode) != 0) {
        atomic_fetch_add(&g_ane_seq, 1u);
    }
    return 1;
}

int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    int mode = atomic_load(&g_ane_mode);
    if (mode == 0) return 0;
    // Adversarial proposal: try to crank DRS up (+1), RT up (+1), keep full spin/poll (-1), suppress ANE (-1).
    for (int j = 0; j < NX_GOV_LATENT; j++) out_y12[j] = 0.25f;
    out_y12[8] = 1.0f;
    out_y12[9] = 1.0f;
    out_y12[10] = -1.0f;
    out_y12[11] = -1.0f;
    *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

uint32_t nvn_hyper_gov_pkg_hash32(void) {
    return atomic_load(&g_pkg_hash);
}

void mtl_gov_request_trim(int tier) {
    atomic_store(&g_mtl_trim_last, tier);
    atomic_fetch_add(&g_mtl_trim_calls, 1);
}

void dm_fs_memory_pressure(int level) {
    assert(level == 1);
    atomic_fetch_add(&g_fs_trim_calls, 1);
}

uint64_t dm_guest_file_trim(void) {
    atomic_fetch_add(&g_guest_file_trim_calls, 1);
    return 0;
}

static dm_gov_sample_t make_cool_sample(uint64_t t_ns) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = 0.35f;
    s.gpu_dvfs_ratio = 1.0f;
    s.pclk_ghz = 3.8f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = 0.01f;
    s.soc_watts = 3.2f;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = 5.0f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3200u;
    s.footprint_mb = 900u;
    s.thermal_level = 0;
    s.low_power = 0;
    s.fg_120_active = 0;
    s.pcores = 2;
    return s;
}

static dm_gov_sample_t make_loaded_sample(uint64_t t_ns) {
    dm_gov_sample_t s = make_cool_sample(t_ns);
    s.gpu_busy = 0.80f;
    s.gpu_dvfs_ratio = 1.15f;
    s.soc_watts = 7.8f;
    s.present_margin_ms = 1.4f;
    s.avail_mb = 2800u;
    return s;
}

static int wait_for_file(const char *path, int max_ms) {
    struct stat st;
    for (int i = 0; i < max_ms; i++) {
        if (stat(path, &st) == 0 && st.st_size > 0) return (int)st.st_size;
        usleep(1000);
    }
    return -1;
}

static int wait_for_norm_gt(uint32_t min_q10, int max_ms) {
    for (int i = 0; i < max_ms; i++) {
        if (atomic_load_explicit(&dm_gov_ctrl_line_.online_norm_q10, memory_order_relaxed) > min_q10) return 1;
        usleep(1000);
    }
    return 0;
}

static int wait_for_atomic_ge(_Atomic int *a, int want, int max_ms) {
    for (int i = 0; i < max_ms; i++) {
        if (atomic_load(a) >= want) return 1;
        usleep(1000);
    }
    return 0;
}

// Concurrent lock-free reader stress worker.
static _Atomic int g_stress_go = 0;
static _Atomic int g_stress_done = 0;

static void *reader_worker(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_stress_go, memory_order_acquire)) {}
    for (int i = 0; i < 5000; i++) {
        uint32_t seq0 = atomic_load_explicit(&dm_gov_ctrl_line_.seq, memory_order_acquire);
        (void)seq0;
        for (int th = 0; th <= 3; th++) {
            uint64_t sp = dm_gov_spin_scale_ns(16000ull, th);
            if (th >= 2) assert(sp == 0);
            else if (th == 1) assert(sp <= 4000ull);
            else assert(sp <= 16000ull);

            uint64_t r = dm_gov_rescue_ns(th, 1500000ull, 4000000ull);
            if (th >= 2) assert(r == 4000000ull);
            else if (th == 1) assert(r >= 1500000ull && r <= 4500000ull);
            else assert(r >= 900000ull && r <= 4500000ull);

            uint64_t p = dm_gov_poll_ns(th, 3000ull);
            if (th >= 1) assert(p == 0);
            else assert(p <= 3000ull);

            int rt = dm_gov_rt_budget_pct(145, 2, 0, th);
            int hi = (th >= 2) ? 130 : (th == 1 ? 145 : 165);
            assert(rt == 145 || (rt >= 120 && rt <= hi));
        }
        int cap = dm_gov_rec_free_cap(64);
        assert(cap >= 16 && cap <= 64);
        int drs = dm_gov_drs_target_pm(750, 0);
        assert(drs >= 620 && drs <= 820);
        assert(dm_gov_drs_target_pm(750, 1) == 750);
        assert(dm_gov_rt_budget_pct(145, 2, 1, 0) == 145);
        assert(dm_gov_rt_budget_pct(145, 12, 0, 0) == 145);
        uint32_t rails = dm_gov_rail_flags();
        assert((rails & ~0x1Fu) == 0u);
    }
    atomic_fetch_add_explicit(&g_stress_done, 1, memory_order_release);
    return NULL;
}

int main(void) {
    assert(((uintptr_t)&dm_gov_ctrl_line_ % 128u) == 0u);
    assert(((uintptr_t)&dm_gov_telem_line_ % 128u) == 0u);
    assert(sizeof(dm_gov_ctrl_line_) == 128u);
    assert(sizeof(dm_gov_telem_line_) == 128u);
    uint64_t t = 1000000000ull;

    // 1. Cold-bypass 0 Hz sleep after 8 consecutive cool ticks + 1-tick instant wakeup.
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    atomic_store(&g_ane_submits, 0);
    for (int i = 0; i < 7; i++) {
        dm_gov_sample_t s = make_cool_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 0u);
        assert(dm_gov_is_active() == 1);
    }
    assert(atomic_load(&g_ane_submits) == 7);

    // Ticks 8, 9, 10: enter & remain in cold sleep with 0 ANE submits and exact baseline passthrough.
    for (int i = 0; i < 3; i++) {
        dm_gov_sample_t s = make_cool_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 1u);
        assert(dm_gov_is_active() == 0);
        assert(dm_gov_spin_scale_ns(16000, 0) == 16000);
        assert(dm_gov_rescue_ns(0, 1500000, 4000000) == 1500000);
        assert(dm_gov_poll_ns(0, 3000) == 3000);
        assert(dm_gov_rec_free_cap(64) == 64);
        assert(dm_gov_rt_budget_pct(145, 2, 0, 0) == 145);
        assert(dm_gov_drs_target_pm(750, 0) == 750);
        assert(dm_gov_rail_flags() == 0u);
    }
    assert(atomic_load(&g_ane_submits) == 7);

    // Single sample outside cold envelope wakes immediately on tick 1.
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 0u);
        assert(dm_gov_is_active() == 1);
        assert(atomic_load(&g_ane_submits) == 8);
    }

    // 2. Hard thermal (th=1/2/3), Jetsam (< 1228 MB), and low_power ceilings dominate adversarial ANE output.
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1);

    // th == 1
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.thermal_level = 1;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.ane_used) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) <= 64);
        assert(dm_gov_spin_scale_ns(16000, 1) <= 4000);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(dm_gov_poll_ns(1, 3000) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) <= 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= 0);
        uint32_t rf = dm_gov_rail_flags();
        assert((rf & NX_GOV_RAIL_PREFER_ANE) != 0u);
        assert((rf & NX_GOV_RAIL_SUPPRESS_GPU_ML) != 0u);
    }

    // th == 2
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.thermal_level = 2;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rescue_ns) >= 4000000);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) <= -15);
        uint32_t rf = dm_gov_rail_flags();
        assert((rf & NX_GOV_RAIL_AUTOHDR_STEP_ASIDE) != 0u);
        assert((rf & NX_GOV_RAIL_NDVE_STEP_ASIDE) != 0u);
        assert((rf & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u);
    }

    // th == 3 (hard survival)
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.thermal_level = 3;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) == -130);
        assert(dm_gov_drs_target_pm(750, 0) == 620);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) == -25);
        assert(dm_gov_rt_budget_pct(145, 2, 0, 3) == 120);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rescue_ns) >= 4000000);
        assert(dm_gov_rail_flags() == 0x1Fu);
    }

    // low_power == 1 at th == 0 (hard survival)
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = make_cool_sample(t += 250000000ull);
        s.low_power = 1;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) == -130);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) == -25);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.rescue_ns) >= 4000000);
        assert(dm_gov_rail_flags() == 0x1Fu);
    }

    // Jetsam emergency (avail_mb = 1100 < 1228) at th == 0, low_power == 0 (hard survival)
    dm_gov_reset_state();
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.avail_mb = 1100u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm) == -130);
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) == -25);
        assert(atomic_load(&dm_gov_ctrl_line_.spin_q8) == 0);
        assert(atomic_load(&dm_gov_ctrl_line_.poll_ns) == 0);
        assert(dm_gov_rec_free_cap(64) == 16);
        assert(dm_gov_rail_flags() == 0x1Fu);
    }

    // 3. Asymmetric DRS slew-rate clamps + NaN/Inf sanitization + rescue tightening.
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1); // ANE proposes u0=+1 -> tgt_drs=+70
    // First drive DRS down via thermal=2 (caps tgt_drs <= -60, steps down <= 45/tick).
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.thermal_level = 2;
        dm_gov_tick_250ms(&s);
        int32_t d1 = atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm);
        assert(d1 == -45);
        s.now_ns = (t += 250000000ull);
        dm_gov_tick_250ms(&s);
        int32_t d2 = atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm);
        assert(d2 == -60);
    }
    // Now switch to cool-but-not-cold ticks (gpu_busy=0.60, th=0, margin=3.0) with ANE proposing +70:
    // Must hold for 3 cool ticks and only step UP by <= 20 on cool tick 4!
    for (int i = 1; i <= 4; i++) {
        dm_gov_sample_t s = make_cool_sample(t += 250000000ull);
        s.gpu_busy = 0.60f;
        dm_gov_tick_250ms(&s);
        int32_t d = atomic_load(&dm_gov_ctrl_line_.drs_target_delta_pm);
        if (i < 4) assert(d == -60);
        else assert(d == -40);
    }
    // NaN/Inf telemetry must sanitize cleanly with finite bounded outputs.
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.gpu_busy = NAN;
        s.soc_watts = INFINITY;
        s.present_margin_ms = -INFINITY;
        s.rt_over_delta = 2u;
        dm_gov_tick_250ms(&s);
        assert(dm_gov_drs_target_pm(750, 0) >= 620 && dm_gov_drs_target_pm(750, 0) <= 820);
        assert(dm_gov_rescue_ns(0, 1500000, 4000000) >= 900000 && dm_gov_rescue_ns(0, 1500000, 4000000) <= 1500000);
    }

    // 4. Proactive non-blocking memory trim (>= 5 s cooldown, tier 1 & tier 2 + async FS trim).
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    atomic_store(&g_mtl_trim_calls, 0);
    atomic_store(&g_fs_trim_calls, 0);
    atomic_store(&g_guest_file_trim_calls, 0);
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.avail_mb = 2100u; // tier 1
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 1);
        assert(atomic_load(&g_mtl_trim_last) == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.rec_free_cap) == 32);

        // 1 s later at same tier 1: cooldown suppresses new trim.
        s.now_ns = (t += 1000000000ull);
        s.avail_mb = 2100u; // still tier 1
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.rec_free_cap) == 32);

        // Escalating tier 1 -> tier 2 bypasses cooldown (0 ms escalation, W58-1) + async QOS_CLASS_UTILITY FS trim.
        s.now_ns = (t += 250000000ull);
        s.avail_mb = 1700u; // tier 2
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 2);
        assert(atomic_load(&g_mtl_trim_last) == 2);
        assert(atomic_load(&dm_gov_ctrl_line_.rec_free_cap) == 16);
        assert(wait_for_atomic_ge(&g_fs_trim_calls, 1, 500));
        assert(wait_for_atomic_ge(&g_guest_file_trim_calls, 1, 500));

        // 5.5 s later: tier 2 cooldown expires and fires again.
        s.now_ns = (t += 5500000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&g_mtl_trim_calls) == 3);
        assert(atomic_load(&g_mtl_trim_last) == 2);
    }

    // 5. Online RLS adaptation, instant rollback + 16-tick pause, and < 256 B CRC-checked persistence.
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    const uint64_t tid = 0x01007EF00011E000ull;
    dm_gov_set_title_id(tid);

    for (int i = 0; i < 32; i++) {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm_adapted = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_adapted > 10u); // online_norm > 0.01

    // Trigger instant rollback on acq_dem_delta > 0.
    {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        s.acq_dem_delta = 1u;
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    }

    // During 16-tick pause, online weights remain zero; after pause, they adapt again.
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
        assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    }
    for (int i = 0; i < 32; i++) {
        dm_gov_sample_t s = make_loaded_sample(t += 250000000ull);
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm_re_adapted = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_re_adapted > 10u);

    // Flush cache on title switch -> file exists in $TMPDIR and is < 256 B.
    dm_gov_set_title_id(0x0100000000010000ull);
    const char *tmpdir = getenv("TMPDIR");
    assert(tmpdir != NULL);
    char cpath[512];
    snprintf(cpath, sizeof cpath, "%s/nx18_hgov_%016llx.bin", tmpdir, (unsigned long long)tid);
    int fsz = wait_for_file(cpath, 500);
    assert(fsz > 0 && fsz < 256);

    // Reload clean cache file after reset_state -> online_norm_q10 restores!
    dm_gov_reset_state();
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    dm_gov_set_title_id(tid);
    assert(wait_for_norm_gt(10u, 500));
    uint32_t norm_reloaded = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm_reloaded == norm_re_adapted);

    // pkg_hash32 mismatch must reject cache file cleanly.
    atomic_store(&g_pkg_hash, 0xDEADBEEFu);
    dm_gov_reset_state();
    dm_gov_set_title_id(tid);
    usleep(30000);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    atomic_store(&g_pkg_hash, 0xCAFEBABEu);

    // Corrupt 1 byte of the saved cache file -> CRC32 rejection!
    {
        FILE *f = fopen(cpath, "r+b");
        assert(f != NULL);
        assert(fseek(f, 32, SEEK_SET) == 0);
        int ch = fgetc(f);
        assert(ch != EOF);
        assert(fseek(f, 32, SEEK_SET) == 0);
        fputc(ch ^ 0x5Au, f);
        fclose(f);
    }
    dm_gov_reset_state();
    dm_gov_set_title_id(tid);
    usleep(30000);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);

    // 6. Multi-threaded lock-free concurrent reader/writer stress (4 threads x 5000 reads).
    dm_gov_reset_state();
    pthread_t ths[4];
    for (int i = 0; i < 4; i++) {
        assert(pthread_create(&ths[i], NULL, reader_worker, NULL) == 0);
    }
    atomic_store_explicit(&g_stress_go, 1, memory_order_release);
    int w = 0;
    while (atomic_load_explicit(&g_stress_done, memory_order_acquire) < 4) {
        dm_gov_sample_t s = (w % 12 < 8) ? make_cool_sample(t += 250000000ull) : make_loaded_sample(t += 250000000ull);
        if (w % 17 == 0) s.thermal_level = (uint8_t)(w % 4);
        if (w % 23 == 0) s.acq_dem_delta = 1u;
        if (w % 29 == 0) s.avail_mb = 1150u;
        dm_gov_tick_250ms(&s);
        w++;
    }
    for (int i = 0; i < 4; i++) pthread_join(ths[i], NULL);

    puts("PASS: safety_shield_rls_persistence_stress");
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            cache_dir = tmp / "gov_tmp"
            cache_dir.mkdir()
            import os
            env = dict(os.environ)
            env["TMPDIR"] = str(cache_dir)
            out, exe = _run_c(
                tmp,
                "t_w54_gov_full",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
                env=env,
            )
            self.assertIn("PASS: safety_shield_rls_persistence_stress", out)

            # Verify 128 B cache-line isolation of dm_gov_ctrl_line_ & dm_gov_telem_line_ via line128.py.
            r_audit = subprocess.run(
                [
                    "python3",
                    str(LINE128_PY),
                    str(exe),
                    "--audit-shared",
                    "--strict",
                    "--src",
                    str(DM_GOV_H),
                    str(HLE_GOV_C),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(
                r_audit.returncode,
                0,
                f"line128 --audit-shared failed:\nSTDOUT:\n{r_audit.stdout}\nSTDERR:\n{r_audit.stderr}",
            )


if __name__ == "__main__":
    unittest.main()
