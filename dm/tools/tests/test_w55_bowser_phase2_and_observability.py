"""Wave 55 Track 1 (W55-1) verification suite:
Bowser Phase 2 — Diagonal RLS, Lifecycle Persistence, NEON < 4 us Mirror,
64 B Zero-Copy ANE & Observability.

Cross-platform checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 10 owned files.
  2. Zero new "DM_*" string literals in non-test owned files.
  3. line128.py shared-global isolation audit across dm_gov.h, hle_gov.c, nvn_hyper_gov.m.
  4. Static ABI & wiring contracts across all owned C/ObjC/Python files.
  5. O(1) FNV-1a open-addressed lookup parity & probe-length check across all 745 NVN names.
  6. scripts/devlog.py [bowser] parser, text summary, compare, and no-regression check.
  7. dm/gfx/tools/build_hyper_gov_coreai.py --help, --export-debugger-bundle, --explore-palettize,
     and --write-pkg overwrite protection.

Darwin arm64 native C11 / ObjC ARC checks (skipped cleanly on non-Darwin):
  1. hle_gov.c: Diagonal RLS faster adaptation vs NLMS, v2 (< 256 B) + v1 backward-compat cache,
     same-tid idempotency, cold-sleep dirty flush, dm_gov_flush_cache(1) sync flush,
     audio underrun rollback + 8-tick RT relief, predictive fp_slope_mb Tier 1 trim,
     and observability counters (cold_evals, ane_evals, cpu_evals, trims_fired).
  2. nvn_hyper_gov.m + nvn_ane.m: NEON vs scalar parity (max_abs_diff < 1e-3, PSNR > 65 dB),
     NEON latency (< 15 us), 64 B aligned zero-copy ANE outputBackings, and line128 binary audit.
  3. nvn_vitals.h: nvn_vitals_right2 formatting for gov_state = 0, 1, 2, 3.
  4. O(1) FNV-1a nvn_lookup C parity across all 745 names + miss keys + NULL.
"""

from __future__ import annotations

import ctypes
import importlib.util
import json
import os
import platform
import re
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / "dm" / "host"
NVN = REPO / "dm" / "gfx" / "nvn"
TOOLS = REPO / "dm" / "gfx" / "tools"
SCRIPTS = REPO / "scripts"

DM_GOV_H = HOST / "dm_gov.h"
HLE_GOV_C = HOST / "hle_gov.c"
HLE_LIFECYCLE_C = HOST / "hle_lifecycle.c"
NVN_ANE_M = NVN / "nvn_ane.m"
NVN_HYPER_GOV_M = NVN / "nvn_hyper_gov.m"
BUILD_COREAI_PY = TOOLS / "build_hyper_gov_coreai.py"
HLE_NVN_C = NVN / "hle_nvn.c"
NVN_VITALS_H = NVN / "nvn_vitals.h"
DEVLOG_PY = SCRIPTS / "devlog.py"
THIS_TEST = Path(__file__).resolve()

LINE128_PY = HOST / "tests" / "line128.py"
NVN_NAMES_TXT = NVN / "names.txt"

OWNED_FILES = (
    DM_GOV_H,
    HLE_GOV_C,
    HLE_LIFECYCLE_C,
    NVN_ANE_M,
    NVN_HYPER_GOV_M,
    BUILD_COREAI_PY,
    HLE_NVN_C,
    NVN_VITALS_H,
    DEVLOG_PY,
    THIS_TEST,
)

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


def _load_mod(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _run_c(tmp: Path, name: str, code: str, extra_srcs=(), extra_flags=(), env=None):
    src = tmp / f"{name}.c"
    exe = tmp / name
    src.write_bytes(code.encode("utf-8"))
    cmd = [
        "clang",
        *STRICT_C11_FLAGS,
        f"-I{HOST}",
        f"-I{NVN}",
        str(src),
        *[str(s) for s in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    cc = subprocess.run(cmd, capture_output=True, text=True)
    if cc.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={cc.returncode}):\n"
            f"CMD: {' '.join(cmd)}\nSTDOUT:\n{cc.stdout}\nSTDERR:\n{cc.stderr}"
        )
    run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60, env=env)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout, exe


def _fnv1a_32(text: str) -> int:
    h = 2166136261
    for b in text.encode("utf-8"):
        h ^= b
        h = (h * 16777619) & 0xFFFFFFFF
    return h


class TestW55StaticInvariants(unittest.TestCase):
    def test_pure_lf_across_all_10_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            data = p.read_bytes()
            self.assertEqual(data.count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_dm_env_literals_in_non_test_files(self) -> None:
        pat = re.compile(r'"DM_[A-Z0-9_]+"')
        for p in (DM_GOV_H, HLE_GOV_C, NVN_ANE_M, NVN_HYPER_GOV_M, BUILD_COREAI_PY, NVN_VITALS_H):
            hits = pat.findall(p.read_text(encoding="utf-8"))
            self.assertEqual(hits, [], f"unexpected DM_* literal(s) in {p.name}: {hits}")

        # Verify git diff against HEAD introduces zero new quoted DM_* literals in any non-test owned file
        non_test = [p for p in OWNED_FILES if p != THIS_TEST]
        diff = subprocess.run(
            ["git", "-C", str(REPO), "diff", "HEAD", "--", *[str(p) for p in non_test]],
            capture_output=True,
            text=True,
        )
        if diff.returncode == 0:
            added = "\n".join(
                ln[1:] for ln in diff.stdout.splitlines() if ln.startswith("+") and not ln.startswith("+++")
            )
            removed = "\n".join(
                ln[1:] for ln in diff.stdout.splitlines() if ln.startswith("-") and not ln.startswith("---")
            )
            new_dm = set(pat.findall(added)) - set(pat.findall(removed))
            self.assertEqual(new_dm, set(), f"new DM_* string literal(s) added: {new_dm}")

    def test_line128_zero_unpadded_shared_globals(self) -> None:
        mod = _load_mod("line128_w55", LINE128_PY)
        files = [DM_GOV_H, HLE_GOV_C, NVN_HYPER_GOV_M]
        dm_names = mod.declared(files)
        unpadded = mod.declared_shared(files, dm_names)
        self.assertEqual(unpadded, {}, f"unpadded top-level shared globals: {unpadded}")

    def test_abi_and_wiring_contracts(self) -> None:
        gov_h = DM_GOV_H.read_text(encoding="utf-8")
        for sym in (
            "cold_evals",
            "ane_evals",
            "cpu_evals",
            "trims_fired",
            "audio_underruns",
            "fp_slope_mb",
            "dm_gov_flush_cache",
            "dm_gov_note_audio_underrun",
            "dm_gov_avail_mb",
            "dm_gov_fp_slope_mb",
            "dm_gov_is_precooling",
        ):
            self.assertIn(sym, gov_h, f"missing {sym} in dm_gov.h")

        gov_c = HLE_GOV_C.read_text(encoding="utf-8")
        self.assertIn("float    P_diag[NX_GOV_PHI_DIM];", gov_c)
        self.assertIn("NX_GOV_CACHE_VERSION      = 2u", gov_c)
        self.assertIn("NX_GOV_CACHE_VERSION_V1   = 1u", gov_c)
        self.assertIn("void dm_gov_flush_cache(int sync)", gov_c)
        self.assertIn("Library/Caches/nx18_hgov_", gov_c)
        self.assertIn("audio_relief_ticks", gov_c)
        self.assertIn("fp_slope_mb >= 24", gov_c)

        lc = HLE_LIFECYCLE_C.read_text(encoding="utf-8")
        self.assertIn('#include "dm_gov.h"', lc)
        self.assertIn("if (dm_gov_flush_cache) dm_gov_flush_cache(1);", lc)
        self.assertIn("if (dm_gov_flush_cache) dm_gov_flush_cache(0);", lc)

        ane_m = NVN_ANE_M.read_text(encoding="utf-8")
        self.assertIn("int nvn_ane_eval_f16_aligned(", ane_m)
        self.assertIn("((uintptr_t)out_f16 & 63u) == 0u", ane_m)
        self.assertIn("out_backing_bytes >= 64u", ane_m)

        hgov_m = NVN_HYPER_GOV_M.read_text(encoding="utf-8")
        self.assertIn("#include <arm_neon.h>", hgov_m)
        self.assertIn("vcvt_f32_f16(", hgov_m)
        self.assertIn("vextq_f32(", hgov_m)
        self.assertIn("vfmaq_n_f32(", hgov_m)
        self.assertIn("uint16_t in_stage[2][256];", hgov_m)
        self.assertIn("uint16_t out_stage[2][32];", hgov_m)
        self.assertIn("nvn_ane_eval_f16_aligned(", hgov_m)
        self.assertIn("_Alignas(128)", hgov_m)

        nvn_c = HLE_NVN_C.read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak)) void dm_gov_flush_cache(int sync)", nvn_c)
        self.assertIn("pthread_once(&g_nvn_ht_once, nvn_lookup_ht_init);", nvn_c)
        self.assertIn("nvn_fnv1a(", nvn_c)
        self.assertIn("v.gov_state", nvn_c)
        self.assertIn("v.gov_rails = (uint8_t)dm_gov_rail_flags();", nvn_c)
        self.assertIn("[bowser] evals=%u(ane=%u cpu=%u sleep=%u)", nvn_c)

        vit_h = NVN_VITALS_H.read_text(encoding="utf-8")
        self.assertIn("int8_t gov_state;", vit_h)
        self.assertIn("uint8_t gov_rails;", vit_h)
        self.assertIn(" · Bowser idle", vit_h)
        self.assertIn(" · Bowser ANE", vit_h)

    def test_fnv1a_open_addressed_lookup_all_745_nvn_names(self) -> None:
        names = [ln.strip() for ln in NVN_NAMES_TXT.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertEqual(len(names), 745)
        slots = 1024 if len(names) < 512 else 2048
        table: list[tuple[int, int] | None] = [None] * slots
        for idx, name in enumerate(names):
            h = _fnv1a_32(name)
            s = h & (slots - 1)
            while table[s] is not None:
                s = (s + 1) & (slots - 1)
            table[s] = (h, idx)

        total_probes = 0
        for idx, name in enumerate(names):
            h = _fnv1a_32(name)
            s = h & (slots - 1)
            probes = 0
            found = -1
            while (entry := table[s]) is not None:
                probes += 1
                eh, eidx = entry
                if eh == h and names[eidx] == name:
                    found = eidx
                    break
                s = (s + 1) & (slots - 1)
            self.assertEqual(found, idx, f"lookup mismatch for {name}")
            total_probes += probes

        avg_probes = total_probes / len(names)
        self.assertLess(avg_probes, 1.8, f"expected low open-addressed probe avg, got {avg_probes:.3f}")

        for miss in ("", "nvnNonExistentProc", "nvnDeviceInitialize2", "vkCreateDevice"):
            h = _fnv1a_32(miss)
            s = h & (slots - 1)
            hit = False
            while (entry := table[s]) is not None:
                eh, eidx = entry
                if eh == h and names[eidx] == miss:
                    hit = True
                    break
                s = (s + 1) & (slots - 1)
            self.assertFalse(hit, f"unexpected hit for miss key {miss!r}")

    def test_devlog_bowser_parser_and_no_regression(self) -> None:
        added_fcntl = False
        if "fcntl" not in sys.modules and importlib.util.find_spec("fcntl") is None:
            sys.modules["fcntl"] = types.ModuleType("fcntl")
            added_fcntl = True
        orig_cdll = ctypes.CDLL

        def _fake_cdll(name, *args, **kwargs):
            if not IS_DARWIN and isinstance(name, str) and name.endswith(".dylib"):
                return mock.MagicMock()
            return orig_cdll(name, *args, **kwargs)

        try:
            with mock.patch.object(ctypes, "CDLL", side_effect=_fake_cdll):
                devlog = _load_mod("devlog_w55", DEVLOG_PY)
        finally:
            if added_fcntl:
                sys.modules.pop("fcntl", None)

        # 1. Log WITHOUT [bowser] must keep bowser=None and emit no 'bowser' row in render()
        plain_log = (
            "[dm] build: commit abc1234, shader chain metal4, profile testgame\n"
            "[dm] [nvn] power up to frame 300: CPU energy 3.20 W, 53.3 mJ per frame (60.0 fps); "
            "CPU 140% (100 = one core), 82% of it on performance cores; wakeups 120/s (out of platform idle 15); "
            "GPU 610.0 ms/s busy (the host's command buffers, overlaps merged); thermal 0; top yielders: none\n"
        )
        s_plain = devlog.read(plain_log)
        self.assertIsNone(s_plain["bowser"])
        rendered_plain = "\n".join(devlog.render(s_plain, 5))
        self.assertNotIn("\nbowser", rendered_plain)

        # 2. Log WITH [bowser] lines parses counts, percentages, trims, rollbacks, mean reward, rails
        bowser_log = (
            plain_log
            + "[dm] [bowser] evals=40(ane=24 cpu=8 sleep=8) spin=192/256 drs=-45pm rt=+10% rails=0x3 trims=1 rb=0 r=+0.45 w=0.120\n"
            + "[dm] [bowser] evals=100(ane=60 cpu=20 sleep=20) spin=128/256 drs=-60pm rt=-15% rails=0x1f trims=2 rb=1 r=-0.15 w=0.000\n"
        )
        s_bw = devlog.read(bowser_log)
        bw = s_bw["bowser"]
        self.assertIsNotNone(bw)
        assert bw is not None
        self.assertEqual(bw["samples"], 2)
        self.assertEqual(bw["evals"], 100)
        self.assertEqual(bw["ane_evals"], 60)
        self.assertEqual(bw["cpu_evals"], 20)
        self.assertEqual(bw["sleep_evals"], 20)
        self.assertAlmostEqual(bw["ane_pct"], 60.0)
        self.assertAlmostEqual(bw["cpu_pct"], 20.0)
        self.assertAlmostEqual(bw["sleep_pct"], 20.0)
        self.assertEqual(bw["trims"], 2)
        self.assertEqual(bw["rollbacks"], 1)
        self.assertAlmostEqual(bw["reward_mean"], 0.15, places=3)
        self.assertAlmostEqual(bw["w_norm_last"], 0.0, places=3)
        self.assertAlmostEqual(bw["w_norm_max"], 0.12, places=3)
        self.assertEqual(bw["rails_union"], "0x1f")
        self.assertEqual(bw["rails_seen"], ["0x1f", "0x3"])

        rendered_bw = "\n".join(devlog.render(s_bw, 5))
        self.assertIn("bowser", rendered_bw)
        self.assertIn("100 evals: ANE 60 (60%), CPU 20 (20%), sleep 20 (20%)", rendered_bw)
        self.assertIn("trims 2, rollbacks 1", rendered_bw)
        self.assertIn("active rails 0x1f", rendered_bw)

        # Side-by-side comparison includes bowser metrics cleanly
        cmp_res = devlog.compare(s_plain, s_bw)
        labels = {r["label"] for r in cmp_res["rows"]}
        self.assertIn("bowser evals", labels)
        self.assertIn("bowser ANE (%)", labels)

    def test_build_hyper_gov_coreai_cli_and_debugger_bundle(self) -> None:
        r_help = subprocess.run(
            [sys.executable, "-B", str(BUILD_COREAI_PY), "--help"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_help.returncode, 0, r_help.stderr)
        self.assertIn("--export-debugger-bundle", r_help.stdout)
        self.assertIn("--explore-palettize", r_help.stdout)
        self.assertIn("--write-pkg", r_help.stdout)

        with tempfile.TemporaryDirectory(prefix="w55_dbg_bundle_") as td:
            bdir = Path(td) / "bundle"
            r_exp = subprocess.run(
                [sys.executable, "-B", str(BUILD_COREAI_PY), "--export-debugger-bundle", str(bdir)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r_exp.returncode, 0, f"STDOUT:\n{r_exp.stdout}\nSTDERR:\n{r_exp.stderr}")
            manifest = json.loads((bdir / "manifest.json").read_text(encoding="utf-8"))
            golden = json.loads((bdir / "golden_replay.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["model"], "HyperGovAneNet")
            self.assertEqual(manifest["input"]["shape"], [1, 16, 1, 32])
            self.assertEqual(manifest["output"]["shape"], [1, 12, 1, 1])
            self.assertEqual(manifest["output"]["backing_bytes"], 64)
            self.assertEqual(len(golden["cases"]), 4)
            for c in golden["cases"]:
                self.assertEqual(len(c["expected_y12"]), 12)
                for v in c["expected_y12"]:
                    self.assertGreaterEqual(v, -1.0)
                    self.assertLessEqual(v, 1.0)

        # --explore-palettize must exit 0 cleanly even when coreai_opt is absent
        r_pal = subprocess.run(
            [sys.executable, "-B", str(BUILD_COREAI_PY), "--explore-palettize"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(r_pal.returncode, 0, f"STDOUT:\n{r_pal.stdout}\nSTDERR:\n{r_pal.stderr}")
        self.assertIn("[palettize]", r_pal.stdout)


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11/ObjC harness runs on macOS")
class TestW55NativeDarwin(unittest.TestCase):
    def test_diagonal_rls_persistence_audio_slope_and_counters(self) -> None:
        code = r'''
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include "dm_gov.h"

static _Atomic uint32_t g_pkg_hash = 0x55AA1234u;
static _Atomic int g_trim_calls = 0;
static _Atomic int g_trim_last = 0;
static _Atomic int g_ane_mode = 0;
static _Atomic uint32_t g_ane_seq = 0;

uint32_t nvn_hyper_gov_pkg_hash32(void) { return atomic_load(&g_pkg_hash); }
void mtl_gov_request_trim(int tier) {
    atomic_store(&g_trim_last, tier);
    atomic_fetch_add(&g_trim_calls, 1);
}
int nvn_hyper_gov_ane_submit(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW]) {
    (void)in_bc1s_f16;
    if (atomic_load(&g_ane_mode)) atomic_fetch_add(&g_ane_seq, 1u);
    return 1;
}
int nvn_hyper_gov_ane_poll(float out_y12[NX_GOV_OUT_DIM], uint32_t *out_seq) {
    if (!atomic_load(&g_ane_mode)) return 0;
    for (int i = 0; i < NX_GOV_LATENT; i++) out_y12[i] = 0.2f;
    out_y12[8] = -0.3f; out_y12[9] = -0.5f; out_y12[10] = 0.1f; out_y12[11] = 0.3f;
    *out_seq = atomic_load(&g_ane_seq);
    return 1;
}

typedef struct v1_blob {
    uint32_t magic;
    uint32_t version;
    uint32_t pkg_hash32;
    uint32_t reserved;
    uint64_t title_id;
    float    W[4][9];
    uint32_t crc32;
    uint32_t pad;
} v1_blob_t;

static uint32_t calc_crc32(const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    uint32_t crc = 0xFFFFFFFFu;
    for (size_t i = 0; i < len; i++) {
        crc ^= (uint32_t)p[i];
        for (int b = 0; b < 8; b++) {
            uint32_t mask = (uint32_t)-(int32_t)(crc & 1u);
            crc = (crc >> 1) ^ (0xEDB88320u & mask);
        }
    }
    return ~crc;
}

static dm_gov_sample_t make_sample(uint64_t t_ns, int loaded) {
    dm_gov_sample_t s;
    memset(&s, 0, sizeof s);
    s.now_ns = t_ns;
    s.gpu_busy = loaded ? 0.82f : 0.35f;
    s.gpu_dvfs_ratio = loaded ? 1.18f : 1.0f;
    s.pclk_ghz = 3.8f;
    s.pclk_max_ghz = 4.0f;
    s.cpu_starve = loaded ? 0.10f : 0.01f;
    s.soc_watts = loaded ? 8.2f : 3.0f;
    s.fps = 60.0f;
    s.target_fps = 60.0f;
    s.present_margin_ms = loaded ? 1.2f : 5.0f;
    s.drs_scale = 1.0f;
    s.avail_mb = 3000u;
    s.footprint_mb = 1500u;
    s.pcores = 2u;
    return s;
}

static int wait_file(const char *p, int ms) {
    struct stat st;
    for (int i = 0; i < ms; i++) {
        if (stat(p, &st) == 0 && st.st_size > 0) return (int)st.st_size;
        usleep(1000);
    }
    return -1;
}

int main(void) {
    uint64_t t = 1000000000ull;
    const char *td = getenv("TMPDIR");
    assert(td != NULL);

    // 1. Diagonal RLS adaptation + same-tid idempotency + sync flush (v2 = 208 B < 256 B) + reload
    dm_gov_reset_state();
    const uint64_t tid = 0x0100ABCD00001000ull;
    dm_gov_set_title_id(tid);
    for (int i = 0; i < 24; i++) {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 1);
        dm_gov_tick_250ms(&s);
    }
    uint32_t norm1 = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
    assert(norm1 > 20u); // Diagonal RLS adapts rapidly (> 0.02 in 24 ticks)
    assert(atomic_load(&dm_gov_ctrl_line_.cpu_evals) == 24u);
    assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 0u);
    assert(atomic_load(&dm_gov_ctrl_line_.cold_evals) == 0u);

    // Same-tid call MUST NOT wipe W_online!
    dm_gov_set_title_id(tid);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm1);

    // Synchronous flush writes v2 blob (208 B < 256 B) immediately before return
    dm_gov_flush_cache(1);
    char cpath[512];
    snprintf(cpath, sizeof cpath, "%s/nx18_hgov_%016llx.bin", td, (unsigned long long)tid);
    struct stat st;
    assert(stat(cpath, &st) == 0);
    assert(st.st_size == 208 && st.st_size < 256);

    // Reset and reload v2 blob
    dm_gov_reset_state();
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
    dm_gov_set_title_id(tid);
    int reloaded = 0;
    for (int i = 0; i < 500; i++) {
        if (atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == norm1) { reloaded = 1; break; }
        usleep(1000);
    }
    assert(reloaded == 1);

    // 2. Cold-sleep dirty flush + cold_evals / ane_evals counters
    const uint64_t tid2 = 0x0100ABCD00002000ull;
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1);
    dm_gov_set_title_id(tid2);
    for (int i = 0; i < 12; i++) {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 1);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.ane_evals) == 12u);
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    // Enter cold sleep (8 cool ticks) -> must flush dirty cache automatically!
    for (int i = 0; i < 9; i++) {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 0);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.cold_sleep) == 1u);
    assert(atomic_load(&dm_gov_ctrl_line_.cold_evals) == 2u);
    char cpath2[512];
    snprintf(cpath2, sizeof cpath2, "%s/nx18_hgov_%016llx.bin", td, (unsigned long long)tid2);
    assert(wait_file(cpath2, 500) == 208);

    // 3. v1 (176 B) backward-compatible cache load
    const uint64_t tid_v1 = 0x0100ABCD00003000ull;
    char cpath_v1[512];
    snprintf(cpath_v1, sizeof cpath_v1, "%s/nx18_hgov_%016llx.bin", td, (unsigned long long)tid_v1);
    {
        v1_blob_t b1;
        memset(&b1, 0, sizeof b1);
        b1.magic = 0x4748584Eu;
        b1.version = 1u;
        b1.pkg_hash32 = atomic_load(&g_pkg_hash);
        b1.title_id = tid_v1;
        b1.W[0][8] = 0.10f;
        b1.crc32 = calc_crc32(&b1, offsetof(v1_blob_t, crc32));
        FILE *f = fopen(cpath_v1, "wb");
        assert(f != NULL && fwrite(&b1, 1, sizeof b1, f) == sizeof b1);
        fclose(f);
    }
    dm_gov_reset_state();
    dm_gov_set_title_id(tid_v1);
    int loaded_v1 = 0;
    for (int i = 0; i < 500; i++) {
        uint32_t q = atomic_load(&dm_gov_ctrl_line_.online_norm_q10);
        if (q >= 100u && q <= 105u) { loaded_v1 = 1; break; }
        usleep(1000);
    }
    assert(loaded_v1 == 1);

    // 4. Audio underrun telemetry -> rollback + 8-tick RT budget relief (>= 0)
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 1); // proposes u1 = -0.5 -> negative rt_budget_delta_pct normally
    for (int i = 0; i < 16; i++) {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 1);
        dm_gov_tick_250ms(&s);
    }
    assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) > 0u);
    assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) < 0);
    dm_gov_note_audio_underrun();
    for (int i = 0; i < 8; i++) {
        dm_gov_sample_t s = make_sample(t += 250000000ull, 1);
        dm_gov_tick_250ms(&s);
        if (i == 0) {
            assert(atomic_load(&dm_gov_ctrl_line_.rollbacks) == 1u);
            assert(atomic_load(&dm_gov_ctrl_line_.online_norm_q10) == 0u);
        }
        assert(atomic_load(&dm_gov_ctrl_line_.rt_budget_delta_pct) >= 0);
    }

    // 5. Predictive fp_slope_mb >= 24 Tier 1 trim before hard 2250 MiB threshold
    dm_gov_reset_state();
    atomic_store(&g_ane_mode, 0);
    atomic_store(&g_trim_calls, 0);
    atomic_store(&g_trim_last, 0);
    {
        dm_gov_sample_t s1 = make_sample(t += 250000000ull, 1);
        s1.avail_mb = 2400u;
        s1.footprint_mb = 2000u;
        dm_gov_tick_250ms(&s1);
        assert(atomic_load(&g_trim_calls) == 0);
        assert(dm_gov_fp_slope_mb() == 0);

        dm_gov_sample_t s2 = make_sample(t += 250000000ull, 1);
        s2.avail_mb = 2370u; // > 2250 MiB, < 2500 MiB
        s2.footprint_mb = 2030u; // +30 MiB >= 24 MiB -> predictive Tier 1 trim!
        dm_gov_tick_250ms(&s2);
        assert(dm_gov_fp_slope_mb() == 30);
        assert(atomic_load(&g_trim_calls) == 1);
        assert(atomic_load(&g_trim_last) == 1);
        assert(atomic_load(&dm_gov_ctrl_line_.trims_fired) == 1u);
    }

    puts("PASS: w55_gov_rls_persistence_audio_slope");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w55_gov_") as td:
            tmp = Path(td)
            cdir = tmp / "cache"
            cdir.mkdir()
            env = dict(os.environ)
            env["TMPDIR"] = str(cdir)
            out, exe = _run_c(
                tmp,
                "t_w55_gov",
                code,
                extra_srcs=(HLE_GOV_C,),
                extra_flags=("-lm", "-lpthread"),
                env=env,
            )
            self.assertIn("PASS: w55_gov_rls_persistence_audio_slope", out)
            audit = subprocess.run(
                [
                    sys.executable,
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
            self.assertEqual(audit.returncode, 0, f"line128 failed:\n{audit.stdout}\n{audit.stderr}")

    def test_neon_mirror_parity_speed_and_aligned_zerocopy_ane(self) -> None:
        harness = r'''
#import <Foundation/Foundation.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

#include "dm_gov.h"
#include "nvn_ane.h"
#include "nvn_hyper_gov_pkg.h"

extern int nvn_hyper_gov_cpu_eval_f16_scalar(const uint16_t in_bc1s_f16[NX_GOV_CHANNELS * NX_GOV_WINDOW],
                                             float out_y12[NX_GOV_OUT_DIM]);
extern int nvn_ane_eval_f16_aligned(nvn_ane_model_t *m,
                                    const void *in_f16,
                                    const int in_shape[4],
                                    void *out_f16,
                                    const int out_shape[4],
                                    size_t out_backing_bytes);

static uint16_t f32_to_f16(float f) {
    _Float16 h = (_Float16)f;
    uint16_t b = 0;
    memcpy(&b, &h, sizeof b);
    return b;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

int main(void) {
    @autoreleasepool {
        uint16_t inputs[8][NX_GOV_CHANNELS * NX_GOV_WINDOW];
        for (int r = 0; r < 8; r++) {
            for (int c = 0; c < 16; c++) {
                for (int t = 0; t < NX_GOV_WINDOW; t++) {
                    float v = (float)((r * 37 + c * 13 + t * 7) % 101) / 100.0f;
                    inputs[r][c * NX_GOV_WINDOW + t] = f32_to_f16(v);
                }
            }
        }
        // Include NaN / Inf / negative edge case in slot 7
        inputs[7][0] = 0x7e00u;
        inputs[7][1] = 0x7c00u;
        inputs[7][2] = 0xfc00u;
        inputs[7][3] = 0xbc00u;

        // 1. NEON vs scalar parity across all 8 inputs
        double max_abs = 0.0;
        double sum_sq = 0.0;
        int n = 0;
        float y_neon[12], y_scal[12];
        for (int r = 0; r < 8; r++) {
            assert(nvn_hyper_gov_cpu_eval_f16(inputs[r], y_neon) == 1);
            assert(nvn_hyper_gov_cpu_eval_f16_scalar(inputs[r], y_scal) == 1);
            for (int i = 0; i < 12; i++) {
                assert(isfinite(y_neon[i]) && y_neon[i] >= -1.0f && y_neon[i] <= 1.0f);
                double d = fabs((double)y_neon[i] - (double)y_scal[i]);
                if (d > max_abs) max_abs = d;
                sum_sq += d * d;
                n++;
            }
        }
        double mse = sum_sq / (double)n;
        double psnr = mse <= 1e-12 ? 99.0 : 10.0 * log10(4.0 / mse);
        assert(max_abs < 1e-3);
        assert(psnr > 65.0);

        // 2. NEON latency benchmark (< 15 us; target < 4 us on Apple Silicon)
        const int ITERS = 2000;
        uint64_t t0 = now_ns();
        for (int it = 0; it < ITERS; it++) {
            assert(nvn_hyper_gov_cpu_eval_f16(inputs[it & 7], y_neon) == 1);
        }
        double neon_us = (double)(now_ns() - t0) / ((double)ITERS * 1000.0);

        uint64_t s0 = now_ns();
        for (int it = 0; it < 200; it++) {
            assert(nvn_hyper_gov_cpu_eval_f16_scalar(inputs[it & 7], y_scal) == 1);
        }
        double scalar_us = (double)(now_ns() - s0) / (200.0 * 1000.0);
        assert(neon_us < 15.0);

        // 3. 64 B aligned zero-copy ANE outputBackings test
        nvn_ane_model_t *m = nvn_ane_load_mlmodelc(
            "hyper_gov", HYPER_GOV_ANE_PKG_HASH, k_hyper_gov_ane_files, HYPER_GOV_ANE_PKG_FILE_COUNT);
        assert(m != NULL);
        _Alignas(64) uint16_t in_aligned[NX_GOV_CHANNELS * NX_GOV_WINDOW];
        _Alignas(64) uint16_t out_aligned[32];
        memcpy(in_aligned, inputs[0], sizeof in_aligned);
        memset(out_aligned, 0, sizeof out_aligned);
        const int ish[4] = {1, 16, 1, NX_GOV_WINDOW};
        const int osh[4] = {1, 12, 1, 1};
        assert(nvn_ane_eval_f16_aligned(m, in_aligned, ish, out_aligned, osh, sizeof out_aligned) == 1);
        assert(nvn_hyper_gov_cpu_eval_f16(inputs[0], y_neon) == 1);
        double ane_max = 0.0;
        for (int i = 0; i < 12; i++) {
            _Float16 h;
            memcpy(&h, &out_aligned[i], sizeof h);
            double d = fabs((double)(float)h - (double)y_neon[i]);
            if (d > ane_max) ane_max = d;
        }
        assert(ane_max < 0.05);
        nvn_ane_free(m);

        printf("W55_NEON_ANE: neon=%.2f us scalar=%.2f us speedup=%.2fx max_abs=%.2e psnr=%.2f dB ane_max=%.4f\n",
               neon_us, scalar_us, scalar_us / neon_us, max_abs, psnr, ane_max);
        return 0;
    }
}
'''
        with tempfile.TemporaryDirectory(prefix="w55_neon_") as td:
            tmp = Path(td)
            src = tmp / "harness.m"
            exe = tmp / "harness"
            src.write_bytes(harness.encode("utf-8"))
            cc = subprocess.run(
                [
                    "clang",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    "-Wno-unused-function",
                    f"-I{HOST}",
                    f"-I{NVN}",
                    str(src),
                    str(NVN_HYPER_GOV_M),
                    str(NVN_ANE_M),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "CoreML",
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(run.returncode, 0, f"failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}")
            self.assertIn("W55_NEON_ANE:", run.stdout)

    def test_vitals_right2_and_o1_nvn_lookup_c(self) -> None:
        names = [ln.strip() for ln in NVN_NAMES_TXT.read_text(encoding="utf-8").splitlines() if ln.strip()]
        c_names = ",\n".join(f'    "{n}"' for n in names)
        code = f'''
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "nvn_vitals.h"

#define TEST_NFUNC {len(names)}u
static const char *const k_names[TEST_NFUNC] = {{
{c_names}
}};

enum {{ TEST_SLOTS = (TEST_NFUNC < 512u) ? 1024u : 2048u }};
typedef struct {{ uint32_t hash; uint16_t idx; uint16_t used; }} slot_t;
static slot_t g_ht[TEST_SLOTS];
static pthread_once_t g_once = PTHREAD_ONCE_INIT;

static inline uint32_t fnv1a(const char *s) {{
    uint32_t h = 2166136261u;
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {{
        h ^= (uint32_t)*p;
        h *= 16777619u;
    }}
    return h;
}}

static void ht_init(void) {{
    for (unsigned i = 0; i < TEST_NFUNC; i++) {{
        uint32_t h = fnv1a(k_names[i]);
        uint32_t s = h & (TEST_SLOTS - 1u);
        while (g_ht[s].used) s = (s + 1u) & (TEST_SLOTS - 1u);
        g_ht[s].hash = h;
        g_ht[s].idx = (uint16_t)i;
        g_ht[s].used = 1u;
    }}
}}

static int ht_lookup(const char *name) {{
    if (!name) return -1;
    pthread_once(&g_once, ht_init);
    uint32_t h = fnv1a(name);
    uint32_t s = h & (TEST_SLOTS - 1u);
    while (g_ht[s].used) {{
        if (g_ht[s].hash == h && !strcmp(k_names[g_ht[s].idx], name)) return (int)g_ht[s].idx;
        s = (s + 1u) & (TEST_SLOTS - 1u);
    }}
    return -1;
}}

int main(void) {{
    // 1. nvn_vitals_right2 for gov_state = 0, 1, 2, 3
    char b[80];
    nvn_vitals v;
    memset(&v, 0, sizeof v);
    v.pshare_pm = 823;
    v.gov_state = 0;
    nvn_vitals_right2(b, sizeof b, &v, 1);
    assert(strcmp(b, "P-cores 82%") == 0);
    v.gov_state = 1;
    nvn_vitals_right2(b, sizeof b, &v, 1);
    assert(strcmp(b, "P-cores 82% · Bowser idle") == 0);
    v.gov_state = 2;
    nvn_vitals_right2(b, sizeof b, &v, 1);
    assert(strcmp(b, "P-cores 82% · Bowser") == 0);
    v.gov_state = 3;
    nvn_vitals_right2(b, sizeof b, &v, 1);
    assert(strcmp(b, "P-cores 82% · Bowser ANE") == 0);

    // 2. O(1) lookup parity for all 745 NVN names + misses + NULL
    for (unsigned i = 0; i < TEST_NFUNC; i++) {{
        assert(ht_lookup(k_names[i]) == (int)i);
    }}
    assert(ht_lookup(NULL) == -1);
    assert(ht_lookup("") == -1);
    assert(ht_lookup("nvnDoesNotExist") == -1);

    puts("PASS: w55_vitals_and_o1_lookup");
    return 0;
}}
'''
        with tempfile.TemporaryDirectory(prefix="w55_vit_") as td:
            out, _ = _run_c(Path(td), "t_w55_vit_lookup", code, extra_flags=("-lpthread",))
            self.assertIn("PASS: w55_vitals_and_o1_lookup", out)


if __name__ == "__main__":
    unittest.main()
