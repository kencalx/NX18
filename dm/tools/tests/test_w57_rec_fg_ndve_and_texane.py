"""Wave 57 Track W57-4 verification suite:
Bowser Governor Deep Wiring across nvn_rec.h, nvn_queue.inc, nvn_framegen.inc,
nvn_ndve.inc, and nvn_tex_ane.inc.

Cross-platform static checks (Windows + Linux + macOS):
  - Pure LF (CR == 0) across all 6 owned files.
  - Zero new/removed DM_* environment switches (env_switches.py --check + allowlists).
  - Zero new unpadded top-level shared _Atomic/lock globals (line128.py audit).
  - Static ABI & wiring contracts for all 5 source files and extraction checks for the
    Darwin runtime harness.

Darwin-native ObjC/C runtime harness (skipped cleanly on non-Darwin):
  1. nvn_rec.h: dm_gov_spin_scale_ns scaling for ubc_spin_ns / rec_note_spin_ns,
     rx_hold_window_ns (500 us / 120 us burst or late / 650 us precool+margin),
     and rx_batch_pool_cap (<=16 -> 4, <=32 -> 8, else 16).
  2. nvn_queue.inc: nq_gov_slope_shed_needed steady low-RAM rec_free_cap <= 16 extension
     and nq_event_poll_ns (4 ms burst-boost cap on unlearned raw waits; 9 -> 3 trim on
     learned raw waits during precooling).
  3. nvn_framegen.inc: fg_idle_frames_limit (300 -> 60 under < 2200 MiB RAM while preserving
     lowered test values), tight_120 GPU margin < 1500 us gate, and NX_GOV_ANE_CLIENT_FG
     admission gate.
  4. nvn_ndve.inc: ndve_ane_power_step_aside rung == 1 ANE allowance under PREFER_ANE +
     NDVE admission (still stepping aside on rung >= 2, th >= 2, lp, bat, gov_aside),
     ndve_trim_idle_subs (120 -> 30 under level == 1 and < 2200 MiB), and
     dm_gov_note_ndve_ane(1u/0u) telemetry.
  5. nvn_tex_ane.inc: NX_GOV_ANE_CLIENT_TEX admission, tex_ane_budget_ok 48 MiB (< 2400 MiB)
     and 0 (< 1850 MiB) caps, and ARC-safe zero-drop/zero-leak FIFO paced drain
     (max 2 per submission under defer_sweeps or tight < 2000 us margin).
"""

from __future__ import annotations

import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
TOOLS_DIR = REPO_ROOT / "dm" / "tools"
HOST_TESTS_DIR = HOST_DIR / "tests"

NVN_REC_H = NVN_DIR / "nvn_rec.h"
NVN_QUEUE_INC = NVN_DIR / "nvn_queue.inc"
NVN_FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
NVN_NDVE_INC = NVN_DIR / "nvn_ndve.inc"
NVN_TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    NVN_REC_H,
    NVN_QUEUE_INC,
    NVN_FRAMEGEN_INC,
    NVN_NDVE_INC,
    NVN_TEX_ANE_INC,
    THIS_TEST,
)


def _load_line128() -> Any:
    spec = importlib.util.spec_from_file_location("line128_w57_4", HOST_TESTS_DIR / "line128.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_fn(src: str, sig_prefix: str) -> str:
    idx = src.find(sig_prefix)
    assert idx >= 0, f"Function not found: {sig_prefix}"
    brace = src.find("{", idx)
    assert brace >= 0, f"Opening brace not found for: {sig_prefix}"
    depth = 0
    for i in range(brace, len(src)):
        c = src[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[idx : i + 1]
    raise AssertionError(f"Unclosed braces in {sig_prefix}")


def _extract_regex(src: str, pattern: str, label: str) -> str:
    m = re.search(pattern, src, re.S)
    assert m is not None, f"Could not extract {label}"
    return m.group(1)


def _extract_snippets() -> dict[str, str]:
    rec = NVN_REC_H.read_text(encoding="utf-8")
    que = NVN_QUEUE_INC.read_text(encoding="utf-8")
    fg = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")
    nd = NVN_NDVE_INC.read_text(encoding="utf-8")
    tx = NVN_TEX_ANE_INC.read_text(encoding="utf-8")

    return {
        "__UBC_SPIN_NS__": _extract_fn(rec, "static inline uint64_t ubc_spin_ns(void)"),
        "__REC_NOTE_SPIN_NS__": _extract_fn(rec, "static inline uint64_t rec_note_spin_ns(void)"),
        "__RX_BATCH_POOL_CAP__": _extract_fn(rec, "static inline int rx_batch_pool_cap(void)"),
        "__RX_HOLD_WINDOW_NS__": _extract_fn(rec, "static inline uint64_t rx_hold_window_ns(void)"),
        "__NQ_SLOPE_SHED__": _extract_fn(que, "static inline int nq_gov_slope_shed_needed(void)"),
        "__NQ_EVENT_POLL_NS__": _extract_fn(que, "static inline long nq_event_poll_ns("),
        "__FG_IDLE_LIMIT__": _extract_fn(fg, "static inline uint64_t fg_idle_frames_limit(void)"),
        "__FG_TIGHT_120__": _extract_regex(
            fg,
            r"(double min_slack_s = \(g_link_mode == 2\) \? 0\.002 : 0\.0025;\n"
            r"\s*int tight_budget = \(g_link_mode == 2 \|\| g_link_mode == 1\) && g_lk_deadline > 0 && \(g_lk_deadline - CACurrentMediaTime\(\)\) < min_slack_s;\n"
            r"\s*if \(!tight_budget && \(g_link_mode == 2 \|\| g_link_mode == 1\) && dm_gov_is_active\(\)\) \{\n"
            r"\s*int32_t m_us = dm_gov_present_margin_us\(\);\n"
            r"\s*int32_t lim_us = \(g_link_mode == 2\) \? 1500 : 1200;\n"
            r"\s*if \(m_us != 0 && m_us < lim_us\) tight_budget = 1;\n"
            r"\s*\})",
            "tight_budget logic in nvn_framegen.inc",
        ),
        "__ND_STEP_ASIDE__": _extract_fn(nd, "static int ndve_ane_power_step_aside(void)"),
        "__ND_TRIM_IDLE__": _extract_fn(nd, "static inline uint64_t ndve_trim_idle_subs(int level)"),
        "__TX_BUDGET_OK__": _extract_fn(tx, "static int tex_ane_budget_ok(uint64_t add_bytes)"),
        "__TX_STEP_ASIDE__": _extract_fn(tx, "static int tex_ane_power_step_aside(void)"),
        "__TX_DRAIN_LIMIT__": _extract_fn(tx, "static inline int tex_ane_drain_limit(void)"),
        "__TX_DRAIN_POP__": _extract_regex(
            tx,
            r"(int max_drain = tex_ane_drain_limit\(\);\n"
            r"\s*int n = 0;\n"
            r"\s*os_unfair_lock_lock\(&g_tex_ane_lk\);.*?"
            r"os_unfair_lock_unlock\(&g_tex_ane_lk\);)",
            "tex_ane_drain_ready pop/shift loop in nvn_tex_ane.inc",
        ),
    }


HARNESS_M = r"""
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "dm_gov.h"
#include "dm_spin.h"

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

#define MLOG(fmt, ...) do { (void)0; } while (0)

// Constants & mocks for extracted functions
enum { UBC_SPIN_NS = 4000, REC_NOTE_SPIN_NS = 4000, RX_BATCH_POOL_MAX = 16 };
enum { FG_IDLE_FRAMES = 300 };
static uint64_t g_fg_idle_frames = FG_IDLE_FRAMES;
static int g_link_mode = 2;
static double g_lk_deadline = 100.0;
static double g_mock_media_time = 99.0;
static double CACurrentMediaTime(void) { return g_mock_media_time; }

static uint64_t g_mock_now_ns = 10000000000ull;
static int g_mock_thermal = 0;
static int g_mock_low_power = 0;
static int g_mock_heat_rung = 0;
static int g_mock_battery = 0;

static uint64_t now_ns(void) { return g_mock_now_ns; }
static int dm_thermal_now(void) { return g_mock_thermal; }
static int nx_thermal_level_now(void) { return g_mock_thermal; }
static int dm_low_power_now(void) { return g_mock_low_power; }
static int nvn_heat_rung(void) { return g_mock_heat_rung; }
static inline uint32_t tex_ane_gov_trim_tier(void) { return atomic_load_explicit(&dm_gov_ctrl_line_.trim_tier, memory_order_relaxed); }
static int front_env_copy(const char *name, char *out, size_t cap) {
    if (strcmp(name, "DM_PRESET") == 0 && g_mock_battery) {
        strlcpy(out, "battery", cap);
        return 1;
    }
    if (cap) out[0] = '\0';
    return 0;
}

// NDVE state
static _Atomic uint64_t g_ndve_power_at;
static _Atomic int g_ndve_th, g_ndve_lp, g_ndve_battery, g_ndve_aside;

// tex_ane state
@interface MockNvPkg : NSObject
@property (nonatomic, assign) uint64_t tag;
@end
@implementation MockNvPkg
@end

typedef struct {
    __weak MockNvPkg *wpk;
    const void *mem;
    uint64_t lsize, stamp, serial;
    uint32_t w, h;
    uint8_t *rgba;
} tex_ane_done_t;

enum { TEX_ANE_READY_CAP = 8 };
static const uint64_t TEX_ANE_MAX_BYTES = 128ull << 20;
static _Atomic uint64_t g_tex_ane_live_bytes;
static _Atomic uint64_t g_tex_ane_power_at;
static _Atomic int g_tex_ane_th, g_tex_ane_lp, g_tex_ane_battery, g_tex_ane_aside;
static uint64_t (*g_rh_avail)(void) = NULL;
static os_unfair_lock g_tex_ane_lk = OS_UNFAIR_LOCK_INIT;
static tex_ane_done_t g_tex_ane_ready[TEX_ANE_READY_CAP];
static int g_tex_ane_ready_n;

// --- Real extracted functions ---
__UBC_SPIN_NS__
__REC_NOTE_SPIN_NS__
__RX_BATCH_POOL_CAP__
__RX_HOLD_WINDOW_NS__
__NQ_SLOPE_SHED__
__NQ_EVENT_POLL_NS__
__FG_IDLE_LIMIT__

static int eval_fg_tight_120(void) {
    __FG_TIGHT_120__
    return tight_budget;
}

__ND_STEP_ASIDE__
__ND_TRIM_IDLE__
__TX_BUDGET_OK__
__TX_STEP_ASIDE__
__TX_DRAIN_LIMIT__

static int pop_ready_batch(tex_ane_done_t batch[TEX_ANE_READY_CAP]) {
    __TX_DRAIN_POP__
    return n;
}

static void reset_gov(void) {
    memset(&dm_gov_ctrl_line_, 0, sizeof dm_gov_ctrl_line_);
    memset(&dm_gov_telem_line_, 0, sizeof dm_gov_telem_line_);
    atomic_store_explicit(&dm_thermal_level_line_.v, 0, memory_order_relaxed);
    atomic_store_explicit(&g_ndve_power_at, 0ull, memory_order_relaxed);
    atomic_store_explicit(&g_tex_ane_power_at, 0ull, memory_order_relaxed);
    atomic_store_explicit(&g_tex_ane_live_bytes, 0ull, memory_order_relaxed);
    g_mock_thermal = 0;
    g_mock_low_power = 0;
    g_mock_heat_rung = 0;
    g_mock_battery = 0;
    g_fg_idle_frames = FG_IDLE_FRAMES;
    g_link_mode = 2;
    g_lk_deadline = 100.0;
    g_mock_media_time = 99.0;
}

static void refresh_power_sample(void) {
    g_mock_now_ns += 2000000000ull;
}

int main(void) {
    @autoreleasepool {
        // 1. nvn_rec.h: spin scaling, hold window, batch pool cap
        reset_gov();
        CHECK(ubc_spin_ns() == 4000ull && rec_note_spin_ns() == 4000ull,
              "rec: inactive + cool keeps exact 4000 ns spin");
        atomic_store(&dm_thermal_level_line_.v, 1);
        CHECK(ubc_spin_ns() == 1000ull && rec_note_spin_ns() == 1000ull,
              "rec: inactive + th==1 scales to 1000 ns");
        atomic_store(&dm_thermal_level_line_.v, 2);
        CHECK(ubc_spin_ns() == 0ull && rec_note_spin_ns() == 0ull,
              "rec: th>=2 zeros client waiter spins");

        atomic_store(&dm_thermal_level_line_.v, 0);
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.spin_q8, 0);
        CHECK(ubc_spin_ns() == 0ull && rec_note_spin_ns() == 0ull,
              "rec: Bowser spin_q8==0 zeros client waiter spins");
        atomic_store(&dm_gov_ctrl_line_.spin_q8, 128);
        CHECK(ubc_spin_ns() == 2000ull && rec_note_spin_ns() == 2000ull,
              "rec: Bowser spin_q8==128 halves client waiter spins to 2000 ns");
        atomic_store(&dm_gov_ctrl_line_.spin_q8, 256);
        CHECK(ubc_spin_ns() == 4000ull && rec_note_spin_ns() == 4000ull,
              "rec: Bowser spin_q8==256 restores 4000 ns");

        reset_gov();
        CHECK(rx_hold_window_ns() == 500000ull, "rec: inactive hold window == 500 us");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        CHECK(rx_hold_window_ns() == 500000ull, "rec: active neutral hold window == 500 us");
        atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_BURST_BOOST);
        CHECK(rx_hold_window_ns() == 120000ull, "rec: BURST_BOOST shortens hold window to 120 us");
        atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
        atomic_store(&dm_gov_telem_line_.present_margin_us, -350);
        CHECK(rx_hold_window_ns() == 120000ull, "rec: negative present margin shortens hold window to 120 us");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 4500);
        atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
        CHECK(rx_hold_window_ns() == 650000ull, "rec: precooling + >4000 us margin extends hold window to 650 us");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 4000);
        CHECK(rx_hold_window_ns() == 500000ull, "rec: precooling + ==4000 us margin keeps 500 us");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 5000);
        atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_BURST_BOOST);
        CHECK(rx_hold_window_ns() == 120000ull, "rec: BURST_BOOST takes precedence over precooling");

        reset_gov();
        CHECK(rx_batch_pool_cap() == 16, "rec: inactive batch pool cap == 16");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 64);
        CHECK(rx_batch_pool_cap() == 16, "rec: rec_free_cap=64 -> batch cap 16");
        atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 32);
        CHECK(rx_batch_pool_cap() == 8, "rec: rec_free_cap=32 -> batch cap 8");
        atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 16);
        CHECK(rx_batch_pool_cap() == 4, "rec: rec_free_cap=16 -> batch cap 4");

        // 2. nvn_queue.inc: steady low-RAM slope shed + mapped_event_wait pacing
        reset_gov();
        CHECK(nq_gov_slope_shed_needed() == 0, "queue: inactive shed == 0");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 16);
        atomic_store(&dm_gov_telem_line_.avail_mb, 1800u);
        atomic_store(&dm_gov_telem_line_.fp_slope_mb, 0);
        CHECK(nq_gov_slope_shed_needed() == 1, "queue: rec_free_cap<=16 sheds even with fp_slope_mb==0");
        atomic_store(&dm_gov_ctrl_line_.rec_free_cap, 32);
        CHECK(nq_gov_slope_shed_needed() == 0, "queue: rec_free_cap==32 + slope==0 does not shed");
        atomic_store(&dm_gov_telem_line_.fp_slope_mb, 20);
        CHECK(nq_gov_slope_shed_needed() == 1, "queue: W55 slope>=20 + avail<2400 still sheds");

        reset_gov();
        CHECK(nq_event_poll_ns(1, 0, 0, 7) == 1000000L, "queue: evt_trace always 1 ms");
        CHECK(nq_event_poll_ns(0, 0, 1, 0) == 10000000L && nq_event_poll_ns(0, 0, 1, 2) == 50000000L,
              "queue: gpu-backed backoff unchanged");
        CHECK(nq_event_poll_ns(0, 0, 0, 7) == 50000000L, "queue: unlearned raw idle hits 50 ms normally");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_BURST_BOOST);
        CHECK(nq_event_poll_ns(0, 0, 0, 2) == 2000000L, "queue: unlearned raw under burst keeps 2 ms at step 2");
        CHECK(nq_event_poll_ns(0, 0, 0, 3) == 4000000L && nq_event_poll_ns(0, 0, 0, 7) == 4000000L,
              "queue: BURST_BOOST caps unlearned raw-event wait at 4 ms");

        atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
        CHECK(nq_event_poll_ns(0, 1, 0, 8) == 1000000L && nq_event_poll_ns(0, 1, 0, 9) == 2000000L,
              "queue: learned raw keeps 9x 1 ms iterations when not precooling");
        atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
        CHECK(nq_event_poll_ns(0, 1, 0, 2) == 1000000L && nq_event_poll_ns(0, 1, 0, 3) == 2000000L &&
              nq_event_poll_ns(0, 1, 0, 4) == 5000000L && nq_event_poll_ns(0, 1, 0, 5) == 16000000L,
              "queue: precooling trims learned raw 1 ms tail from 9 to 3 iterations");

        // 3. nvn_framegen.inc: idle limit, tight_120 margin gate, ANE admission
        reset_gov();
        CHECK(fg_idle_frames_limit() == 300ull, "fg: default idle limit == 300");
        atomic_store(&dm_gov_telem_line_.avail_mb, 2200u);
        CHECK(fg_idle_frames_limit() == 300ull, "fg: avail==2200 keeps 300");
        atomic_store(&dm_gov_telem_line_.avail_mb, 2199u);
        CHECK(fg_idle_frames_limit() == 60ull, "fg: avail<2200 shortens idle limit to 60");
        g_fg_idle_frames = 3ull;
        CHECK(fg_idle_frames_limit() == 3ull, "fg: lowered test g_fg_idle_frames=3 preserved under low RAM");
        g_fg_idle_frames = FG_IDLE_FRAMES;

        reset_gov();
        atomic_store(&dm_gov_telem_line_.present_margin_us, 1000);
        CHECK(eval_fg_tight_120() == 0, "fg: inactive governor does not trigger tight_120");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        CHECK(eval_fg_tight_120() == 1, "fg: 120 Hz + active + margin 1000 us -> tight_120==1");
        atomic_store(&dm_gov_telem_line_.present_margin_us, -200);
        CHECK(eval_fg_tight_120() == 1, "fg: 120 Hz + active + negative margin -> tight_120==1");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 0);
        CHECK(eval_fg_tight_120() == 0, "fg: unknown margin == 0 does not trigger tight_120");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 1500);
        CHECK(eval_fg_tight_120() == 0, "fg: margin == 1500 us does not trigger tight_120");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 900);
        g_link_mode = 1;
        CHECK(eval_fg_tight_120() == 1, "fg: 60 Hz link triggers tight_budget below 1200 us");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 1200);
        CHECK(eval_fg_tight_120() == 0, "fg: 60 Hz link margin == 1200 us does not trigger tight_budget");
        atomic_store(&dm_gov_telem_line_.present_margin_us, 900);
        g_link_mode = 0;
        CHECK(eval_fg_tight_120() == 0, "fg: unlinked mode 0 does not trigger tight_budget");
        CHECK(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 1, "fg: default ane_admit_mask admits FG");
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_CLIENT_AUTOHDR);
        CHECK(dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) == 0, "fg: cleared FG admit bit blocks FG ANE");

        // 4. nvn_ndve.inc: rung==1 ANE allowance, trim idle threshold, telemetry
        reset_gov();
        g_mock_heat_rung = 1;
        refresh_power_sample();
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: inactive + rung==1 steps aside (baseline)");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.rail_flags, NX_GOV_RAIL_PREFER_ANE);
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        CHECK(ndve_ane_power_step_aside() == 0, "ndve: rung==1 + th<2 + PREFER_ANE + admitted stays active");
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_CLIENT_FG);
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: rung==1 steps aside when NDVE not admitted");
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        atomic_store(&dm_gov_ctrl_line_.rail_flags, NX_GOV_RAIL_PREFER_ANE | NX_GOV_RAIL_NDVE_STEP_ASIDE);
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: gov_aside overrides rung==1 allowance");
        atomic_store(&dm_gov_ctrl_line_.rail_flags, NX_GOV_RAIL_PREFER_ANE);
        g_mock_heat_rung = 2;
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: rung>=2 always steps aside");
        g_mock_heat_rung = 1;
        g_mock_thermal = 2;
        refresh_power_sample();
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: th>=2 always steps aside");
        g_mock_thermal = 0;
        g_mock_low_power = 1;
        refresh_power_sample();
        CHECK(ndve_ane_power_step_aside() == 1, "ndve: low power always steps aside");

        reset_gov();
        CHECK(ndve_trim_idle_subs(1) == 120ull, "ndve: level==1 default idle_subs == 120");
        atomic_store(&dm_gov_telem_line_.avail_mb, 2199u);
        CHECK(ndve_trim_idle_subs(1) == 30ull, "ndve: level==1 + avail<2200 shortens idle_subs to 30");
        CHECK(ndve_trim_idle_subs(2) == 120ull, "ndve: level==2 keeps 120 (forced elsewhere)");
        dm_gov_note_ndve_ane(1u);
        CHECK(atomic_load(&dm_gov_telem_line_.ndve_ane_inflight) == 1u, "ndve: dm_gov_note_ndve_ane(1u) published");
        dm_gov_note_ndve_ane(0u);
        CHECK(atomic_load(&dm_gov_telem_line_.ndve_ane_inflight) == 0u, "ndve: dm_gov_note_ndve_ane(0u) cleared");

        // 5. nvn_tex_ane.inc: admission, budget scaling, zero-drop paced drain
        reset_gov();
        CHECK(tex_ane_budget_ok(100ull << 20) == 1, "tex_ane: default 128 MiB budget allows 100 MiB");
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_CLIENT_FG | NX_GOV_ANE_CLIENT_AUTOHDR);
        CHECK(tex_ane_budget_ok(1ull << 20) == 0 && tex_ane_power_step_aside() == 1,
              "tex_ane: denied when NX_GOV_ANE_CLIENT_TEX cleared");
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        CHECK(tex_ane_budget_ok(100ull << 20) == 1 && tex_ane_power_step_aside() == 0,
              "tex_ane: admitted restores 128 MiB budget");
        atomic_store(&dm_gov_telem_line_.avail_mb, 2399u);
        CHECK(tex_ane_budget_ok(48ull << 20) == 1, "tex_ane: avail<2400 allows up to 48 MiB");
        CHECK(tex_ane_budget_ok((48ull << 20) + 1ull) == 0, "tex_ane: avail<2400 rejects >48 MiB");
        atomic_store(&dm_gov_telem_line_.avail_mb, 1849u);
        CHECK(tex_ane_budget_ok(4096ull) == 0, "tex_ane: avail<1850 rejects all new tex_ane allocations");

        // Zero-drop / zero-leak FIFO paced drain under defer_sweeps
        reset_gov();
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_DEFER_SWEEPS);
        CHECK(tex_ane_drain_limit() == 2, "tex_ane: defer_sweeps caps drain limit at 2");
        NSMutableArray<MockNvPkg *> *pkgs = [NSMutableArray array];
        for (int i = 0; i < 7; i++) {
            MockNvPkg *p = [MockNvPkg new];
            p.tag = (uint64_t)(i + 1);
            [pkgs addObject:p];
            uint8_t *buf = (uint8_t *)malloc(16);
            buf[0] = (uint8_t)(i + 1);
            g_tex_ane_ready[g_tex_ane_ready_n++] = (tex_ane_done_t){
                .wpk = p, .serial = (uint64_t)(i + 1), .w = 64, .h = 64, .rgba = buf
            };
        }
        uint64_t seen[16];
        int nseen = 0;
        const int expect_counts[4] = {2, 2, 2, 1};
        const int expect_rem[4] = {5, 3, 1, 0};
        for (int step = 0; step < 4; step++) {
            tex_ane_done_t batch[TEX_ANE_READY_CAP];
            int got = pop_ready_batch(batch);
            CHECK(got == expect_counts[step], "tex_ane: defer_sweeps drains <= 2 entries per call");
            CHECK(g_tex_ane_ready_n == expect_rem[step], "tex_ane: remaining queue count exact after shift");
            for (int i = 0; i < got; i++) {
                MockNvPkg *sp = batch[i].wpk;
                CHECK(sp != nil && sp.tag == batch[i].serial && batch[i].rgba && batch[i].rgba[0] == (uint8_t)batch[i].serial,
                      "tex_ane: ARC __weak wpk & payload intact after shift");
                seen[nseen++] = batch[i].serial;
                free(batch[i].rgba);
            }
            for (int k = g_tex_ane_ready_n; k < TEX_ANE_READY_CAP; k++) {
                CHECK(g_tex_ane_ready[k].wpk == nil && g_tex_ane_ready[k].rgba == NULL,
                      "tex_ane: vacated tail slot cleanly cleared");
            }
        }
        CHECK(nseen == 7, "tex_ane: all 7 entries drained with zero drops");
        for (int i = 0; i < 7; i++) {
            CHECK(seen[i] == (uint64_t)(i + 1), "tex_ane: strict FIFO ordering preserved");
        }

        // Tight present margin (< 2000 us) pacing + interleaved enqueue + full drain when clear
        atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
        atomic_store(&dm_gov_telem_line_.present_margin_us, 1200);
        CHECK(tex_ane_drain_limit() == 2, "tex_ane: tight <2000 us margin caps drain limit at 2");
        for (int i = 0; i < 3; i++) {
            uint8_t *buf = (uint8_t *)malloc(16);
            buf[0] = (uint8_t)(10 + i);
            g_tex_ane_ready[g_tex_ane_ready_n++] = (tex_ane_done_t){
                .wpk = pkgs[i], .serial = (uint64_t)(10 + i), .w = 64, .h = 64, .rgba = buf
            };
        }
        tex_ane_done_t b1[TEX_ANE_READY_CAP];
        int g1 = pop_ready_batch(b1);
        CHECK(g1 == 2 && g_tex_ane_ready_n == 1 && b1[0].serial == 10 && b1[1].serial == 11,
              "tex_ane: tight margin pops 2 and leaves 1");
        free(b1[0].rgba); free(b1[1].rgba);
        // Interleave a new ready entry while 1 remains
        {
            uint8_t *buf = (uint8_t *)malloc(16);
            buf[0] = 13;
            g_tex_ane_ready[g_tex_ane_ready_n++] = (tex_ane_done_t){
                .wpk = pkgs[3], .serial = 13, .w = 64, .h = 64, .rgba = buf
            };
        }
        atomic_store(&dm_gov_telem_line_.present_margin_us, 3000);
        CHECK(tex_ane_drain_limit() == TEX_ANE_READY_CAP, "tex_ane: >=2000 us margin restores full drain");
        tex_ane_done_t b2[TEX_ANE_READY_CAP];
        int g2 = pop_ready_batch(b2);
        CHECK(g2 == 2 && g_tex_ane_ready_n == 0 && b2[0].serial == 12 && b2[1].serial == 13,
              "tex_ane: interleaved enqueue + full drain preserves exact FIFO order");
        free(b2[0].rgba); free(b2[1].rgba);

        printf("W57-4 runtime: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW57RecFgNdveAndTexAneStatic(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        r = subprocess.run(
            [sys.executable, "-B", str(TOOLS_DIR / "env_switches.py"), "--check"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, f"env_switches.py --check failed:\n{r.stdout}\n{r.stderr}")

        allowlists = {
            NVN_REC_H: {
                "DM_NVN_CUT_HOLD",
                "DM_NVN_ENC_THREAD",
                "DM_NVN_PASS_REPEAT",
                "DM_NVN_REC_BLK",
                "DM_NVN_SUB_IDLE_FB",
                "DM_NVN_SUB_MERGE",
                "DM_NVN_UB_COPY_THREAD",
            },
            NVN_FRAMEGEN_INC: {
                "DM_FRAMEGEN",
                "DM_FRAMEGEN_MOTION",
                "DM_FRAMEGEN_HOST_MOTION",
                "DM_FRAMEGEN_JITTER",
                "DM_FRAMEGEN_120",
                "DM_FRAMEGEN_MAX_1080",
                "DM_FRAMEGEN_MODE",
                "DM_FRAMEGEN_ECO",
                "DM_FRAMEGEN_VEL_SCALE",
                "DM_PRESET",
                "DM_FRAMEGEN_ANE",
                "DM_FRAMEGEN_SHOT",
            },
            NVN_NDVE_INC: {"DM_NDVE_ANE", "DM_NDVE_ENGINE", "DM_PRESET"},
            NVN_TEX_ANE_INC: {"DM_TEX_ANE", "DM_PRESET"},
        }
        for path, allowed in allowlists.items():
            found = set(re.findall(r'"(DM_[A-Z0-9_]+)"', path.read_text(encoding="utf-8")))
            self.assertEqual(found, allowed, f"DM_* switch mismatch in {path.name}: {found ^ allowed}")

    def test_line128_no_new_unpadded_shared_globals(self) -> None:
        mod = _load_line128()
        src_files = [NVN_REC_H, NVN_QUEUE_INC, NVN_FRAMEGEN_INC, NVN_NDVE_INC, NVN_TEX_ANE_INC]
        dm_names = mod.declared(src_files)
        shared = mod.declared_shared(src_files, dm_names)
        for bad in (
            "ubc_spin_ns",
            "rec_note_spin_ns",
            "rx_batch_pool_cap",
            "rx_hold_window_ns",
            "nq_event_poll_ns",
            "fg_idle_frames_limit",
            "ndve_trim_idle_subs",
            "tex_ane_drain_limit",
        ):
            self.assertNotIn(bad, shared)

    def test_w57_4_static_contracts_and_extractions(self) -> None:
        rec = NVN_REC_H.read_text(encoding="utf-8")
        self.assertIn("dm_gov_spin_scale_ns(UBC_SPIN_NS", rec)
        self.assertIn("dm_gov_spin_scale_ns(REC_NOTE_SPIN_NS", rec)
        self.assertIn("if (!spin_ns || !dm_spin_ge64(&g_ubc_done, seq, spin_ns, UBC_SPIN))", rec)
        self.assertIn("if (spin_ns && dm_spin_ge64(p, v, spin_ns, REC_NOTE_SPIN))", rec)
        self.assertIn("uint64_t hold_ns = rx_hold_window_ns();", rec)
        self.assertIn("hold_ns = 120000ull;", rec)
        self.assertIn("hold_ns = 650000ull;", rec)
        self.assertIn("const int cap = rx_batch_pool_cap();", rec)
        self.assertIn("if (g_rx_batch_nfree < cap)", rec)

        que = NVN_QUEUE_INC.read_text(encoding="utf-8")
        self.assertIn("if (dm_gov_rec_free_cap(64) <= 16) return 1;", que)
        self.assertIn("avail_mb > 0u && avail_mb < 2400u && fp_slope_mb >= 20", que)
        self.assertIn("unsigned raw_fast = dm_gov_is_precooling() ? 3u : 9u;", que)
        self.assertIn("(dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u && poll_ns > 4000000L", que)

        fg = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")
        self.assertIn("if (av > 0u && av < 2200u && lim > 60ull) lim = 60ull;", fg)
        self.assertIn("if (m_us != 0 && m_us < lim_us) tight_budget = 1;", fg)
        self.assertGreaterEqual(fg.count("dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG)"), 3)

        nd = NVN_NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("dm_gov_ane_admit(NX_GOV_ANE_CLIENT_NDVE)", nd)
        self.assertIn("dm_gov_note_ndve_ane(1u);", nd)
        self.assertIn("dm_gov_note_ndve_ane(0u);", nd)
        self.assertIn("if (av > 0u && av < 2200u) return 30ull;", nd)
        self.assertIn("int rung_allow_ane = (rung == 1 && th < 2 && !gov_aside &&", nd)

        tx = NVN_TEX_ANE_INC.read_text(encoding="utf-8")
        self.assertIn("if (!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX)) return 0;", tx)
        self.assertIn("!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX)", tx)
        self.assertIn("if (gov_av > 0u && gov_av < 1850u) return 0;", tx)
        self.assertIn("(gov_av > 0u && gov_av < 2400u) ? (48ull << 20) : TEX_ANE_MAX_BYTES", tx)
        self.assertIn("if (dm_gov_shield_defer_sweeps()) return 2;", tx)
        self.assertIn("if (m_us != 0 && m_us < 2000) return 2;", tx)
        drain_fn = _extract_fn(tx, "static void tex_ane_drain_ready(void)")
        self.assertNotIn("memmove(", drain_fn, "Must not memmove structs containing ARC __weak fields")
        self.assertIn("g_tex_ane_ready[i] = g_tex_ane_ready[i + n];", drain_fn)
        self.assertIn("g_tex_ane_ready_n = rem;", drain_fn)

        snippets = _extract_snippets()
        self.assertEqual(len(snippets), 14)


@unittest.skipUnless(sys.platform == "darwin", "ObjC/C runtime harness runs on macOS")
class TestW57RecFgNdveAndTexAneDarwin(unittest.TestCase):
    def test_w57_4_runtime_behaviors(self) -> None:
        snippets = _extract_snippets()
        src_text = HARNESS_M
        for tok, code in snippets.items():
            src_text = src_text.replace(tok, code)

        with tempfile.TemporaryDirectory(prefix="w57_4_") as td:
            tdir = Path(td)
            src = tdir / "t_w57_4.m"
            exe = tdir / "t_w57_4"
            src.write_bytes(src_text.encode("utf-8"))
            cc = subprocess.run(
                [
                    "clang",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Wno-unused-function",
                    f"-I{HOST_DIR}",
                    f"-I{NVN_DIR}",
                    str(src),
                    "-framework",
                    "Foundation",
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"W57-4 harness compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            if run.stdout:
                sys.stdout.write("\n[W57-4]\n" + run.stdout)
                sys.stdout.flush()
            self.assertEqual(
                run.returncode,
                0,
                f"W57-4 harness failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}",
            )
            self.assertIn("0 failed", run.stdout)


if __name__ == "__main__":
    unittest.main()
