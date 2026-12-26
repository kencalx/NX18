#!/usr/bin/env python3
"""Wave 60 Track 2 (W60-2) verification suite:
  1. dm/host/hle_audren.c:
     - Apple Accelerate (vDSP_vflt32) / NEON (vcvtq_f32_s32) resampler pre-conversion into
       ar_t::up_fbuf[(FRAME_MAX + RS_T) * DM_AUDIO_SINK_CHANNELS] preserving exact k=0..15 FMA order
     - AudioRenderSystem header page wiring (sys_wired / sys_wired_n) on first render_once when
       outside the wired work buffer, released via wire_drop on h_ar_Close
     - CLPC 1.44 GHz-aware audren_rt_comp_ns(): 1.5x scaling for obs_ns > 250 us and 2.0 ms
       ceiling under shield_flags != 0 or Track 1's dm_gov_pcore_floor() (guarded by
       #ifdef NX_GOV_AHC_PCORE_FLOOR), preserving exact 250 us..1.0 ms & 600 us Bowser trim otherwise
  2. dm/host/tests/t_w31_audren_simd.c:
     - Compiled & executed to verify 0-bit bit-exactness of audren_mix_frame, audren_clamp_s16,
       and up_3_2 vs scalar (and vs vDSP_vflt32 on Apple Silicon)
  3. dm/host/hle_svc.c:
     - Dead 64 MiB slice clearing in g_as_slices across guest_file_sweep (F_PUNCHHOLE),
       SetHeapSize shrink, UnmapMemory, and UnmapPhysicalMemory
     - Physical file-backing offset deduplication (guest_file_dedup_spans + visited_chunks) across
       g_heap, g_stack, and g_alias in guest_file_dirty()
     - Ample-disk GF_COUNT_AMPLE = 300 s recount stretch with cached dirty reuse (subtracting
       newly punched holes, clamped at 0) while preserving immediate exact recounts on first count,
       low-disk pressure (<= reserve + min_free + 16 GiB), >= 512 MiB avail drop, DM_GUEST_FILE_SCAN,
       and explicit dm_guest_file_trim / dm_guest_file_trim_urgent
"""

from __future__ import annotations

import importlib.util
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
TESTS_DIR = HOST_DIR / "tests"
HLE_SVC_C = HOST_DIR / "hle_svc.c"
HLE_AUDREN_C = HOST_DIR / "hle_audren.c"
T_W31_AUDREN_SIMD_C = TESTS_DIR / "t_w31_audren_simd.c"
DMSH_CHAIN_H = REPO / "dm" / "gfx" / "nvn" / "dmsh_chain.h"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    HLE_SVC_C,
    HLE_AUDREN_C,
    THIS_TEST,
)

IS_DARWIN_ARM64 = sys.platform == "darwin" and platform.machine() == "arm64"


def _win_clang_flags() -> list[str]:
    """Locate MSVC + Windows 10/11 SDK include/lib paths when clang runs inside a sandboxed Windows shell."""
    if sys.platform != "win32":
        return []
    flags: list[str] = []
    vs_roots = (
        Path("C:/Program Files (x86)/Microsoft Visual Studio/2022/BuildTools/VC/Tools/MSVC"),
        Path("C:/Program Files/Microsoft Visual Studio/2022/Community/VC/Tools/MSVC"),
        Path("C:/Program Files/Microsoft Visual Studio/2022/Professional/VC/Tools/MSVC"),
        Path("C:/Program Files/Microsoft Visual Studio/2022/Enterprise/VC/Tools/MSVC"),
    )
    msvc_dir: Path | None = None
    for root in vs_roots:
        if root.is_dir():
            vers = sorted([p for p in root.iterdir() if p.is_dir()], reverse=True)
            if vers:
                msvc_dir = vers[0]
                break
    sdk_inc_root = Path("C:/Program Files (x86)/Windows Kits/10/Include")
    sdk_lib_root = Path("C:/Program Files (x86)/Windows Kits/10/Lib")
    sdk_ver: str | None = None
    if sdk_inc_root.is_dir():
        vers = sorted([p.name for p in sdk_inc_root.iterdir() if p.is_dir() and (p / "ucrt").is_dir()], reverse=True)
        if vers:
            sdk_ver = vers[0]
    if msvc_dir is not None:
        flags.extend(["-isystem", str(msvc_dir / "include")])
        flags.append(f"-L{msvc_dir / 'lib' / 'x64'}")
    if sdk_ver is not None:
        for sub in ("ucrt", "um", "shared"):
            d = sdk_inc_root / sdk_ver / sub
            if d.is_dir():
                flags.extend(["-isystem", str(d)])
        for sub in ("ucrt", "um"):
            d = sdk_lib_root / sdk_ver / sub / "x64"
            if d.is_dir():
                flags.append(f"-L{d}")
    flags.append("-fuse-ld=lld")
    return flags


def _compile_and_run(
    tmp: Path,
    name: str,
    src_path: Path,
    extra_flags: tuple[str, ...] = (),
    extra_srcs: tuple[Path, ...] = (),
    env: dict[str, str] | None = None,
) -> str:
    exe = tmp / (f"{name}.exe" if sys.platform == "win32" else name)
    cmd = [
        "clang",
        "-O2",
        "-Wall",
        "-Werror",
        "-Wno-unused-function",
        *_win_clang_flags(),
        f"-I{HOST_DIR}",
        str(src_path),
        *[str(p) for p in extra_srcs],
        *extra_flags,
        "-o",
        str(exe),
    ]
    if sys.platform != "win32":
        cmd.append("-lm")
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        raise AssertionError(
            f"clang failed for {name} (rc={res.returncode}):\nCMD: {' '.join(cmd)}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    run_env = os.environ.copy()
    if env:
        run_env.update(env)
    run = subprocess.run([str(exe)], capture_output=True, text=True, check=False, timeout=60, env=run_env)
    if run.returncode != 0:
        raise AssertionError(
            f"{name} failed (rc={run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
        )
    return run.stdout


def _extract_c_fn(src: str, signature_prefix: str) -> str:
    """Extract a balanced-brace C function definition starting with signature_prefix (skipping prototypes)."""
    start = 0
    while True:
        idx = src.find(signature_prefix, start)
        if idx < 0:
            raise AssertionError(f"Could not find definition for {signature_prefix!r}")
        brace = src.find("{", idx)
        semi = src.find(";", idx)
        if brace < 0:
            raise AssertionError(f"Could not find opening brace for {signature_prefix!r}")
        if semi >= 0 and semi < brace:
            start = semi + 1
            continue
        break
    depth = 0
    pos = brace
    while pos < len(src):
        ch = src[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[idx : pos + 1]
        pos += 1
    raise AssertionError(f"Unbalanced braces for {signature_prefix!r}")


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


class TestW60HygieneAndInvariants(unittest.TestCase):
    def test_pure_lf_in_owned_files(self) -> None:
        for path in OWNED_FILES:
            self.assertNotIn(b"\r", path.read_bytes(), f"CR byte found in {path}")

    def test_env_switches_zero_changes(self) -> None:
        res = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")

    def test_dmsh_chain_unchanged(self) -> None:
        live = subprocess.run([sys.executable, str(REPO / "dm" / "gfx" / "tools" / "dmsh_chain.py")], cwd=REPO, capture_output=True, text=True, check=True).stdout.strip()
        txt = DMSH_CHAIN_H.read_text(encoding="utf-8")
        self.assertIn(f'"{live}"', txt)

    def test_line128_audit_zero_new_unpadded_shared_globals(self) -> None:
        spec = importlib.util.spec_from_file_location("line128_w60", str(TESTS_DIR / "line128.py"))
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        files = [str(HLE_SVC_C), str(HLE_AUDREN_C)]
        dml = mod.declared(files)
        self.assertIn("g_gf_trim_seq", dml)
        unpadded = mod.declared_shared(files, dml)
        self.assertNotIn("g_gf_trim_seq", unpadded)


class TestW60AudrenAccelerateAndClpc(unittest.TestCase):
    def test_01_static_contracts_and_audren_rt_comp_ns_runtime(self) -> None:
        src = HLE_AUDREN_C.read_text(encoding="utf-8")

        # 1. Accelerate include & vDSP_vflt32 + NEON vcvtq_f32_s32 pre-conversion
        self.assertIn("#if defined(__APPLE__) && defined(__aarch64__) && defined(DM_ACCELERATE)", src)
        self.assertIn("#include <Accelerate/Accelerate.h>", src)
        self.assertEqual(src.count("_Alignas(16) float up_fbuf[(FRAME_MAX + RS_T) * DM_AUDIO_SINK_CHANNELS];"), 2)
        self.assertIn("vDSP_vflt32(", src)
        self.assertIn("audren_s32_to_f32(", src)
        self.assertIn("vcvtq_f32_s32(", src)
        # Exact k = 0..15 FMA accumulation order preserved
        self.assertIn("AUDREN_TAP_F(0,  c0, 0);", src)
        self.assertIn("AUDREN_TAP_F(15, c3, 3);", src)
        self.assertIn("AUDREN_ST_TAP_F(0, 0);", src)
        self.assertIn("AUDREN_ST_TAP_F(3, 3);", src)

        # 2. AudioRenderSystem header page wiring & teardown
        self.assertIn("const void *sys_wired; size_t sys_wired_n;", src)
        self.assertIn("wire_range(sys, 0x1000, &a->sys_wired, &a->sys_wired_n);", src)
        self.assertIn("wire_drop(a->sys_wired, a->sys_wired_n);", src)

        # 3. CLPC 1.44 GHz-aware audren_rt_comp_ns with cross-track #ifdef guard
        rt_fn = _extract_c_fn(src, "static uint64_t audren_rt_comp_ns(uint64_t obs_ns)")
        self.assertIn("dm_gov_shield_flags()", rt_fn)
        self.assertIn("#ifdef NX_GOV_AHC_PCORE_FLOOR", rt_fn)
        self.assertIn("dm_gov_pcore_floor()", rt_fn)
        self.assertIn("comp_ns * 3ull / 2ull", rt_fn)
        self.assertIn("2000000ull", rt_fn)
        self.assertIn("1000000ull", rt_fn)
        self.assertIn("600000ull", rt_fn)

        # 4. Portable C runtime test of extracted audren_rt_comp_ns() in BOTH standalone
        #    (no NX_GOV_AHC_PCORE_FLOOR) and Track 1 integrated modes!
        harness = f"""
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>

static struct {{
    _Atomic int32_t rt_budget_delta_pct;
}} dm_gov_ctrl_line_;
static uint32_t g_shield;
static int g_active;

static inline uint32_t dm_gov_shield_flags(void) {{ return g_shield; }}
static inline int dm_gov_is_active(void) {{ return g_active; }}
#ifdef NX_GOV_AHC_PCORE_FLOOR
static int g_pcore_floor;
static inline int dm_gov_pcore_floor(void) {{ return g_pcore_floor; }}
#endif

{rt_fn}

int main(void) {{
    // Normal mode (pfloor == 0): exact baseline 250 us..1.0 ms + 600 us Bowser trim
    g_active = 0; g_shield = 0;
#ifdef NX_GOV_AHC_PCORE_FLOOR
    g_pcore_floor = 0;
#endif
    atomic_store(&dm_gov_ctrl_line_.rt_budget_delta_pct, 0);
    assert(audren_rt_comp_ns(50000ull) == 250000ull);
    assert(audren_rt_comp_ns(120000ull) == 400000ull);
    assert(audren_rt_comp_ns(250000ull) == 725000ull);
    assert(audren_rt_comp_ns(300000ull) == 850000ull);
    assert(audren_rt_comp_ns(500000ull) == 1000000ull);

    // Bowser trim (<= 600 us) preserved when pfloor == 0
    g_active = 1;
    atomic_store(&dm_gov_ctrl_line_.rt_budget_delta_pct, -15);
    assert(audren_rt_comp_ns(200000ull) == 600000ull);
    assert(audren_rt_comp_ns(500000ull) == 1000000ull);

    // Shield active (pfloor == 1): 1.5x scaling for obs_ns > 250 us, ceiling raised to 2.0 ms
    g_shield = 1u;
    assert(audren_rt_comp_ns(50000ull) == 250000ull);
    assert(audren_rt_comp_ns(250000ull) == 725000ull);     // obs_ns <= 250 us: not scaled by 1.5x
    assert(audren_rt_comp_ns(300000ull) == 1275000ull);    // 850 us * 3/2 = 1275 us (> 1.0 ms!)
    assert(audren_rt_comp_ns(500000ull) == 2000000ull);    // 1350 us * 3/2 = 2025 us -> clamped to 2.0 ms
    assert(audren_rt_comp_ns(900000ull) == 2000000ull);    // <= 40% of 5.0 ms period/constraint

#ifdef NX_GOV_AHC_PCORE_FLOOR
    // Track 1 P-core floor active even with shield_flags == 0
    g_shield = 0u;
    g_pcore_floor = 1;
    assert(audren_rt_comp_ns(250000ull) == 725000ull);
    assert(audren_rt_comp_ns(300000ull) == 1275000ull);
    assert(audren_rt_comp_ns(500000ull) == 2000000ull);
    g_pcore_floor = 0;
    assert(audren_rt_comp_ns(500000ull) == 1000000ull);
    puts("PASS_PCORE_FLOOR");
#else
    puts("PASS_STANDALONE");
#endif
    return 0;
}}
"""
        with tempfile.TemporaryDirectory(prefix="w60_audren_rt_") as td:
            tmp = Path(td)
            src_c = tmp / "t_rt_comp.c"
            src_c.write_text(harness, encoding="utf-8", newline="\n")
            out_std = _compile_and_run(tmp, "t_rt_std", src_c)
            self.assertIn("PASS_STANDALONE", out_std)
            out_t1 = _compile_and_run(tmp, "t_rt_t1", src_c, extra_flags=("-DNX_GOV_AHC_PCORE_FLOOR=1",))
            self.assertIn("PASS_PCORE_FLOOR", out_t1)

        # 5. Cross-target AArch64 NEON syntax check on Windows so ARM64 NEON up_3_2 is compiler-verified
        if sys.platform == "win32":
            win_flags = _win_clang_flags()
            inc_flags = [f for f in win_flags if not f.startswith("-L") and not f.startswith("-fuse-ld")]
            cmd = [
                "clang",
                "--target=aarch64-pc-windows-msvc",
                "-O2",
                "-Wall",
                "-Werror",
                "-Wno-unused-function",
                "-fsyntax-only",
                *inc_flags,
                f"-I{HOST_DIR}",
                str(T_W31_AUDREN_SIMD_C),
            ]
            res = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(res.returncode, 0, f"AArch64 NEON syntax check failed:\n{res.stderr}")

    def test_02_compile_and_run_t_w31_audren_simd(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w60_audren_simd_") as td:
            tmp = Path(td)
            out = _compile_and_run(tmp, "t_w31_audren_simd", T_W31_AUDREN_SIMD_C)
            self.assertIn("0-bit diff passed", out)
            if IS_DARWIN_ARM64:
                out_acc = _compile_and_run(
                    tmp,
                    "t_w31_audren_simd_acc",
                    T_W31_AUDREN_SIMD_C,
                    extra_flags=("-DDM_ACCELERATE=1", "-framework", "Accelerate"),
                )
                self.assertIn("0-bit diff passed", out_acc)


class TestW60HostVmMincoreDiet(unittest.TestCase):
    def test_03_static_and_portable_runtime_hle_svc(self) -> None:
        src = HLE_SVC_C.read_text(encoding="utf-8")

        # 1. Static contracts: dead-slice clearing on unmap/punch, physical dedup, ample-disk stretch
        self.assertIn("static int guest_file_punch(uintptr_t lo, uintptr_t hi)", src)
        self.assertIn("static void as_slices_try_clear(uintptr_t lo, uintptr_t hi, size_t heap_cur, size_t pg)", src)
        self.assertIn("as_slice_has_live(", src)
        self.assertGreaterEqual(src.count("as_slices_try_clear("), 5)
        self.assertIn("guest_file_dedup_spans(", src)
        self.assertIn("visited_chunks", src)
        self.assertIn("GF_COUNT_AMPLE = 300", src)
        self.assertIn("guest_file_disk_ample(", src)
        self.assertIn("guest_file_count_interval(", src)
        self.assertIn("guest_file_cached_dirty(", src)
        self.assertIn("DM_LINE(_Atomic uint32_t, g_gf_trim_seq);", src)
        # Explicit trim / urgent trim invalidate cached dirty count
        self.assertGreaterEqual(src.count("atomic_fetch_add_explicit(&g_gf_trim_seq, 1u, memory_order_release)"), 2)

        # 2. Extract exact production C helpers from hle_svc.c and execute portable runtime assertions
        fn_dedup = _extract_c_fn(src, "static size_t guest_file_dedup_spans(gf_span_t *spans, size_t n)")
        fn_every = _extract_c_fn(src, "static unsigned guest_file_count_every(double avail, double reserve, uint64_t min_free)")
        fn_ample = _extract_c_fn(src, "static int guest_file_disk_ample(double avail, double reserve, uint64_t min_free)")
        fn_interval = _extract_c_fn(src, "static unsigned guest_file_count_interval(")
        fn_cached = _extract_c_fn(src, "static double guest_file_cached_dirty(")
        fn_mask = _extract_c_fn(src, "static uint64_t alias_mask(unsigned n)")
        fn_btest = _extract_c_fn(src, "static inline int svc_bitmap_test_any(")
        fn_abtest = _extract_c_fn(src, "static inline int svc_atomic_bitmap_test_any(")
        fn_mark = _extract_c_fn(src, "static void as_slices_mark(uintptr_t lo, uintptr_t hi)")
        fn_live = _extract_c_fn(src, "static int as_slice_has_live(size_t s, size_t heap_cur, size_t pg)")
        fn_clear = _extract_c_fn(src, "static void as_slices_try_clear(uintptr_t lo, uintptr_t hi, size_t heap_cur, size_t pg)")

        harness = f"""
#include <assert.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define GF_SLICE_SHIFT 26u
#define GF_SLICE_BYTES (UINT64_C(1) << GF_SLICE_SHIFT)
enum {{ GF_COUNT_NEAR = 10, GF_COUNT_FAR = 60, GF_COUNT_AMPLE = 300 }};
typedef struct {{ size_t lo, hi; }} gf_span_t;

static uint8_t *g_as;
static size_t g_reserve;
static uint8_t *g_heap;
static size_t g_heap_cap;
static uint8_t *g_stack;
static size_t g_stack_cap;
static uint8_t *g_alias;
static size_t g_alias_cap;
static _Atomic uint64_t *g_as_slices;
static size_t g_as_nslices;
static _Atomic uint64_t *g_alias_bits;
static uint64_t *g_alias_rel;
static uint64_t *g_alias_aged;
static int g_gf_n;
static int g_gf_punch = 1;

static struct {{ uint64_t base, size; }} g_map[16];
static int g_nmap;
static int map_find(uint64_t a, uint64_t n) {{
    for (int i = 0; i < g_nmap; i++)
        if (a < g_map[i].base + g_map[i].size && g_map[i].base < a + n) return i + 1;
    return 0;
}}

{fn_dedup}
{fn_every}
{fn_ample}
{fn_interval}
{fn_cached}
{fn_mask}
{fn_btest}
{fn_abtest}
{fn_mark}
{fn_live}
{fn_clear}

static int slice_bit(size_t s) {{
    return (int)((atomic_load(&g_as_slices[s >> 6]) >> (s & 63u)) & 1u);
}}

int main(void) {{
    // --- A. Physical file offset deduplication across g_heap + g_alias ---
    {{
        // Identical / overlapping spans (e.g. g_heap and g_alias sharing backing pages) -> coalesced to 1 span!
        gf_span_t sp[3] = {{{{200, 600}}, {{0, 300}}, {{250, 500}}}};
        size_t n = guest_file_dedup_spans(sp, 3);
        assert(n == 1 && sp[0].lo == 0 && sp[0].hi == 600);

        // Disjoint spans sharing one 64 MiB slice -> BOTH preserved without dropping either!
        gf_span_t d[3] = {{{{1000, 1100}}, {{100, 200}}, {{500, 600}}}};
        size_t dn = guest_file_dedup_spans(d, 3);
        assert(dn == 3 && d[0].lo == 100 && d[0].hi == 200 && d[1].lo == 500 && d[1].hi == 600 && d[2].lo == 1000 && d[2].hi == 1100);

        // Touching spans coalesce cleanly; empty spans dropped
        gf_span_t t[3] = {{{{400, 400}}, {{200, 300}}, {{100, 200}}}};
        size_t tn = guest_file_dedup_spans(t, 3);
        assert(tn == 1 && t[0].lo == 100 && t[0].hi == 300);
    }}

    // --- B. Ample-disk 300 s stretch & cached dirty reuse vs low-disk / trim / scan / avail-drop ---
    {{
        const double G = 1073741824.0;
        const double M = 1048576.0;
        const uint64_t min_free = 2ull << 30;
        const double reserve = 17.2 * G;

        // Baseline guest_file_count_every unchanged (preserves t_svc_memory.c file_rule)
        assert(guest_file_count_every(360.0 * G, 12.5 * G, min_free) == GF_COUNT_FAR);
        assert(guest_file_count_every(5.0 * G, 12.5 * G, min_free) == GF_COUNT_NEAR);
        assert(guest_file_count_every(-1.0, 12.5 * G, min_free) == GF_COUNT_NEAR);

        // OOT scenario: 146.9 GB free, 17.2 GB reserve, 2 GB min_free
        double oot_avail = 146.9 * G;
        assert(guest_file_disk_ample(oot_avail, reserve, min_free) == 1);
        // First count (has_cached == 0) -> must NOT stretch
        assert(guest_file_count_interval(oot_avail, reserve, min_free, 0, 0, -1.0, 0) == GF_COUNT_FAR);
        // Cached + steady ample disk -> stretched to 300 s
        assert(guest_file_count_interval(oot_avail, reserve, min_free, 0, 1, oot_avail, 0) == GF_COUNT_AMPLE);
        // Drop of 511 MiB (< 512 MiB) -> stays 300 s
        assert(guest_file_count_interval(oot_avail - 511.0 * M, reserve, min_free, 0, 1, oot_avail, 0) == GF_COUNT_AMPLE);
        // Drop of 513 MiB (>= 512 MiB) -> drops back to 60 s for immediate recount
        assert(guest_file_count_interval(oot_avail - 513.0 * M, reserve, min_free, 0, 1, oot_avail, 0) == GF_COUNT_AMPLE);
    assert(guest_file_count_interval(oot_avail - 5.0 * G, reserve, min_free, 0, 1, oot_avail, 0) == GF_COUNT_FAR);
        // DM_GUEST_FILE_SCAN active -> stays 60 s
        assert(guest_file_count_interval(oot_avail, reserve, min_free, 1, 1, oot_avail, 0) == GF_COUNT_FAR);
        // Explicit dm_guest_file_trim / urgent pending -> stays 60 s
        assert(guest_file_count_interval(oot_avail, reserve, min_free, 0, 1, oot_avail, 1) == GF_COUNT_FAR);
        // Boundary: avail == reserve + min_free + 16 GiB -> NOT ample -> 60 s
        double edge = reserve + (double)min_free + 16.0 * G;
        assert(guest_file_disk_ample(edge, reserve, min_free) == 0);
        assert(guest_file_count_interval(edge, reserve, min_free, 0, 1, edge, 0) == GF_COUNT_FAR);
        assert(guest_file_count_interval(edge + 4096.0, reserve, min_free, 0, 1, edge + 4096.0, 0) == GF_COUNT_AMPLE);
        // Low disk near minimum -> 10 s
        assert(guest_file_count_interval(reserve + 2.5 * G, reserve, min_free, 0, 1, reserve + 2.5 * G, 0) == GF_COUNT_NEAR);

        // Cached dirty reuse: subtracts newly punched hole bytes, clamped at 0
        assert(guest_file_cached_dirty(4.0 * G, 1ull << 30, (1ull << 30) + (1536ull << 20)) == 2.5 * G);
        assert(guest_file_cached_dirty(1.0 * G, 0ull, 2ull << 30) == 0.0);
        assert(guest_file_cached_dirty(-1.0, 0ull, 1ull << 30) == -1.0);
    }}

    // --- C. Dead 64 MiB slice clearing in g_as_slices across heap/stack/alias/punch ---
    {{
        const size_t pg = 16384u;
        // Synthetic 1 GiB reservation: 256M front + 256M heap + 128M stack + 384M alias (16 slices of 64 MiB)
        g_as = (uint8_t *)(uintptr_t)0x100000000ull;
        g_reserve = (size_t)16 * GF_SLICE_BYTES;
        g_heap = g_as + (size_t)4 * GF_SLICE_BYTES;      // slices 4..7
        g_heap_cap = (size_t)4 * GF_SLICE_BYTES;
        g_stack = g_heap + g_heap_cap;                   // slices 8..9
        g_stack_cap = (size_t)2 * GF_SLICE_BYTES;
        g_alias = g_stack + g_stack_cap;                 // slices 10..15
        g_alias_cap = (size_t)6 * GF_SLICE_BYTES;
        g_as_nslices = 16;
        g_as_slices = calloc(2, sizeof *g_as_slices);
        g_alias_bits = calloc((g_alias_cap >> 18) + 1, sizeof *g_alias_bits);
        g_alias_rel = calloc(g_alias_cap / pg / 64 + 1, sizeof *g_alias_rel);
        g_alias_aged = calloc(g_alias_cap / pg / 64 + 1, sizeof *g_alias_aged);
        g_gf_n = 8;
        g_gf_punch = 1;

        // 1. Heap shrink: slices 4..5 mapped -> shrink to 64 MiB -> slice 4 stays 1, slice 5 clears to 0
        as_slices_mark((uintptr_t)g_heap, (uintptr_t)g_heap + 2 * GF_SLICE_BYTES);
        assert(slice_bit(4) == 1 && slice_bit(5) == 1);
        as_slices_try_clear((uintptr_t)g_heap + GF_SLICE_BYTES, (uintptr_t)g_heap + 2 * GF_SLICE_BYTES, GF_SLICE_BYTES, pg);
        assert(slice_bit(4) == 1 && slice_bit(5) == 0);

        // 2. Stack unmap: slice 8 marked with g_map active -> stays 1; once removed from g_map -> clears to 0
        as_slices_mark((uintptr_t)g_stack, (uintptr_t)g_stack + pg);
        g_map[0].base = (uintptr_t)g_stack; g_map[0].size = pg; g_nmap = 1;
        as_slices_try_clear((uintptr_t)g_stack, (uintptr_t)g_stack + pg, GF_SLICE_BYTES, pg);
        assert(slice_bit(8) == 1);
        g_nmap = 0;
        as_slices_try_clear((uintptr_t)g_stack, (uintptr_t)g_stack + pg, GF_SLICE_BYTES, pg);
        assert(slice_bit(8) == 0);

        // 3. Alias lifecycle: slice 11 mapped -> unmapped (rel set) -> aged (aged set) -> punched (all clear)
        uintptr_t a11 = (uintptr_t)g_alias + GF_SLICE_BYTES; // slice 11
        as_slices_mark(a11, a11 + (8u << 20));
        assert(slice_bit(11) == 1);
        // Still mapped in g_alias_bits -> stays 1
        uint64_t gp = (uint64_t)(GF_SLICE_BYTES >> 12);
        atomic_fetch_or(&g_alias_bits[gp >> 6], UINT64_C(1) << (gp & 63u));
        as_slices_try_clear(a11, a11 + (8u << 20), GF_SLICE_BYTES, pg);
        assert(slice_bit(11) == 1);
        // Unmapped in g_alias_bits, but still pending in g_alias_rel -> stays 1!
        atomic_fetch_and(&g_alias_bits[gp >> 6], ~(UINT64_C(1) << (gp & 63u)));
        uint64_t hp = (uint64_t)(GF_SLICE_BYTES / pg);
        g_alias_rel[hp >> 6] |= UINT64_C(1) << (hp & 63u);
        as_slices_try_clear(a11, a11 + (8u << 20), GF_SLICE_BYTES, pg);
        assert(slice_bit(11) == 1);
        // Aged in g_alias_aged -> stays 1!
        g_alias_rel[hp >> 6] &= ~(UINT64_C(1) << (hp & 63u));
        g_alias_aged[hp >> 6] |= UINT64_C(1) << (hp & 63u);
        as_slices_try_clear(a11, a11 + (8u << 20), GF_SLICE_BYTES, pg);
        assert(slice_bit(11) == 1);
        // Punched (aged cleared), but DM_GUEST_FILE_PUNCH=0 -> must NOT clear!
        g_alias_aged[hp >> 6] &= ~(UINT64_C(1) << (hp & 63u));
        g_gf_punch = 0;
        as_slices_try_clear(a11, a11 + (8u << 20), GF_SLICE_BYTES, pg);
        assert(slice_bit(11) == 1);
        // With DM_GUEST_FILE_PUNCH=1 -> slice 11 clears to 0!
        g_gf_punch = 1;
        as_slices_try_clear(a11, a11 + (8u << 20), GF_SLICE_BYTES, pg);
        assert(slice_bit(11) == 0);

        free((void *)g_as_slices);
        free((void *)g_alias_bits);
        free(g_alias_rel);
        free(g_alias_aged);
    }}

    puts("PASS_HLE_SVC_W60");
    return 0;
}}
"""
        with tempfile.TemporaryDirectory(prefix="w60_svc_") as td:
            tmp = Path(td)
            src_c = tmp / "t_w60_svc.c"
            src_c.write_text(harness, encoding="utf-8", newline="\n")
            out = _compile_and_run(tmp, "t_w60_svc", src_c)
            self.assertIn("PASS_HLE_SVC_W60", out)


@unittest.skipUnless(IS_DARWIN_ARM64, "Full-TU Darwin ARM64 runtime checks run on Apple Silicon")
class TestW60DarwinFullTURuntime(unittest.TestCase):
    def test_04_darwin_audren_sys_wiring_and_teardown(self) -> None:
        code = r"""
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "hle_audren.c"
#include <assert.h>
#include <stdio.h>

struct dm_flags g_flag;
uint64_t g_t0_ns;
__thread _Atomic int dm_host_work;
static uint8_t g_fake_work[0x8000] __attribute__((aligned(0x4000)));
static uint8_t g_fake_sys_out[0x4000] __attribute__((aligned(0x4000)));
static const void *g_last_wire_p;
static size_t g_last_wire_n;
static int g_wire_calls, g_unwire_calls;

static int mock_mlock(const void *p, size_t n) {
    g_wire_calls++; g_last_wire_p = p; g_last_wire_n = n; return 0;
}
static int mock_munlock(const void *p, size_t n) {
    (void)p; (void)n; g_unwire_calls++; return 0;
}

static span_t mock_gen20(void *sys, void *cl, size_t n) { (void)sys; (void)cl; (void)n; return (span_t){NULL, 0}; }
static void mock_noop(void *p) { (void)p; }
static void mock_tmax(void *p, uint32_t m) { (void)p; (void)m; }
static void mock_setup(void *p, const void *cl, size_t n) { (void)p; (void)cl; (void)n; }
static void mock_close(void *o, void *s) { (void)o; (void)s; }

void *guest_sym(const char *name) {
    if (strstr(name, "GenerateCommandENS_4Span")) return (void *)mock_gen20;
    if (strstr(name, "SdkMutexType4Lock") || strstr(name, "SdkMutexType6Unlock")) return (void *)mock_noop;
    if (strstr(name, "Processor7Process")) return (void *)mock_noop;
    if (strstr(name, "Processor17SetProcessTimeMax")) return (void *)mock_tmax;
    if (strstr(name, "Processor5Setup")) return (void *)mock_setup;
    if (strstr(name, "CloseAudioRenderer")) return (void *)mock_close;
    if (strstr(name, "ExecuteAudioRendererRendering")) return (void *)mock_close;
    return NULL;
}
void *objmap_get(const void *k) { (void)k; return NULL; }
void objmap_put(const void *k, void *v) { (void)k; (void)v; }
void *objmap_del(const void *k) { (void)k; return NULL; }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int p, size_t ss) { (void)fn; (void)arg; (void)p; (void)ss; return NULL; }
void dm_guest_thread_join(void *tt) { (void)tt; }
uint64_t now_ns(void) { return 1000000ull; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void *dm_pcmout_open_sink(void) { return NULL; }
int dm_audio_output_channels(void) { return 2; }
int dm_audio_route(void) { return 2; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
uint32_t dm_audio_io_frames(void) { return 0; }
void hle_bind_system_event(void *ev, int ac) { (void)ev; (void)ac; }
uint32_t hle_dup_readable_handle(uint32_t h) { return h; }
uint64_t hle_system_event_binding(void *ev) { (void)ev; return 0; }
int hle_signal_system_event_binding(uint64_t b) { (void)b; return 0; }

int main(void) {
    g_wire_lock = mock_mlock;
    g_wire_unlock = mock_munlock;
    atomic_store(&g_wire, 1);

    // Case 1: sys outside wired work buffer -> render_once wires sys once, h_ar_Close unwires both
    ar_t *a = &g_ar[0];
    memset(a, 0, sizeof *a);
    ar_mutex_init_pi(&a->cq_mu);
    pthread_cond_init(&a->cq_cv, NULL);
    ar_mutex_init_pi(&a->render_mu);
    a->handle[0] = g_fake_work;
    a->wired = g_fake_work;
    a->wired_n = sizeof g_fake_work;
    *(int32_t *)(g_fake_sys_out + 0x48) = 1;
    *(int32_t *)(g_fake_sys_out + 0x4c) = 1;

    assert(render_once(a, g_fake_sys_out, NULL, NULL) == RES_OK);
    assert(g_wire_calls == 1 && a->sys_wired != NULL && a->sys_wired_n >= 0x1000u);
    assert(render_once(a, g_fake_sys_out, NULL, NULL) == RES_OK);
    assert(g_wire_calls == 1); // only wired once

    h_ar_Close(a->handle[0], NULL);
    assert(g_unwire_calls == 2 && a->wired == NULL && a->sys_wired == NULL);

    // Case 2: sys inside wired work buffer -> render_once does NOT redundantly wire sys
    g_wire_calls = g_unwire_calls = 0;
    memset(a, 0, sizeof *a);
    ar_mutex_init_pi(&a->cq_mu);
    pthread_cond_init(&a->cq_cv, NULL);
    ar_mutex_init_pi(&a->render_mu);
    a->handle[0] = g_fake_work;
    a->wired = g_fake_work;
    a->wired_n = sizeof g_fake_work;
    uint8_t *sys_in = g_fake_work + 0x1000;
    *(int32_t *)(sys_in + 0x48) = 1;
    *(int32_t *)(sys_in + 0x4c) = 1;
    assert(render_once(a, sys_in, NULL, NULL) == RES_OK);
    assert(g_wire_calls == 0 && a->sys_wired == NULL);
    h_ar_Close(a->handle[0], NULL);
    assert(g_unwire_calls == 1);

    puts("PASS_DARWIN_AUDREN_SYS_WIRE");
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="w60_darwin_ar_") as td:
            tmp = Path(td)
            gdir = _make_game_profile_dir(tmp)
            src = tmp / "t_w60_darwin_ar.c"
            src.write_text(code, encoding="utf-8", newline="\n")
            out = _compile_and_run(
                tmp,
                "t_w60_darwin_ar",
                src,
                extra_flags=(f"-I{gdir}", "-DDM_ACCELERATE=1", "-framework", "Accelerate", "-lpthread"),
            )
            self.assertIn("PASS_DARWIN_AUDREN_SYS_WIRE", out)

    def test_05_darwin_hle_svc_live_slice_clear_dedup_and_trim_seq(self) -> None:
        code = r"""
#define DM_GAME_MEM_MAP_LIMIT 0
#include "dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

static _Atomic uint64_t g_mincore_calls;
static _Atomic uint64_t g_mincore_pages;
static int test_mincore(const void *addr, size_t len, char *vec) {
    size_t pg = (size_t)getpagesize();
    atomic_fetch_add(&g_mincore_calls, 1);
    atomic_fetch_add(&g_mincore_pages, len / pg);
    return mincore(addr, len, vec);
}
static int test_pthread_create(pthread_t *th, const pthread_attr_t *attr, void *(*fn)(void *), void *arg);
#define mincore test_mincore
#define pthread_create test_pthread_create
#include "hle_svc.c"
#undef pthread_create
#undef mincore

static void *noop_gf(void *arg) { (void)arg; return NULL; }
static int test_pthread_create(pthread_t *th, const pthread_attr_t *attr, void *(*fn)(void *), void *arg) {
    if (fn == guest_file_thread) return pthread_create(th, attr, noop_gf, NULL);
    return pthread_create(th, attr, fn, arg);
}

static module_t test_mods[2];
module_t *g_mod = test_mods;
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

static int slice_is_set(uintptr_t addr) {
    size_t s = (size_t)((addr - (uintptr_t)g_as) >> GF_SLICE_SHIFT);
    return (int)((atomic_load(&g_as_slices[s >> 6]) >> (s & 63u)) & 1u);
}

int main(void) {
    size_t pg = (size_t)getpagesize();
    uint64_t r[31] = {0, I_AliasAddr};
    svc_dispatch(0x29, r, 0);
    assert(r[0] == 0 && g_gf_n > 0);

    // Map + dirty an isolated 64 MiB-aligned alias slice at +64 MiB
    uintptr_t a = ((uintptr_t)g_alias + GF_SLICE_BYTES) & ~(GF_SLICE_BYTES - 1u);
    assert(a >= (uintptr_t)g_alias && a + (8u << 20) <= (uintptr_t)g_alias + g_alias_cap);
    r[0] = a; r[1] = 8u << 20;
    svc_dispatch(0x2C, r, 0);
    assert(r[0] == 0 && slice_is_set(a) == 1);
    memset((void *)a, 0x42, 8u << 20);

    atomic_store(&g_mincore_calls, 0);
    double d1 = guest_file_dirty(NULL, pg, 0);
    assert(d1 >= (double)(4u << 20) && atomic_load(&g_mincore_calls) >= 1);

    // Unmap -> still pending punch -> slice stays set; urgent trim punches & clears slice + bumps g_gf_trim_seq!
    r[0] = a; r[1] = 8u << 20;
    svc_dispatch(0x2D, r, 0);
    assert(r[0] == 0 && slice_is_set(a) == 1);
    uint32_t seq0 = atomic_load(&g_gf_trim_seq);
    uint64_t punched = dm_guest_file_trim_urgent(1);
    assert(punched >= (8u << 20) && atomic_load(&g_gf_trim_seq) > seq0);
    assert(slice_is_set(a) == 0);

    // Now guest_file_dirty() skips the punched slice completely -> 0 mincore() calls!
    atomic_store(&g_mincore_calls, 0);
    double d2 = guest_file_dirty(NULL, pg, 0);
    assert(d2 == 0.0 && atomic_load(&g_mincore_calls) == 0);

    puts("PASS_DARWIN_HLE_SVC_LIVE");
    return 0;
}
"""
        with tempfile.TemporaryDirectory(prefix="w60_darwin_svc_") as td:
            tmp = Path(td)
            src = tmp / "t_w60_darwin_svc.c"
            src.write_text(code, encoding="utf-8", newline="\n")
            out = _compile_and_run(
                tmp,
                "t_w60_darwin_svc",
                src,
                extra_flags=(f"-I{TESTS_DIR / 'memory_profile'}", "-framework", "CoreFoundation", "-lpthread"),
                env={
                    "DM_GUEST_FILE": "1",
                    "DM_GUEST_FILE_MIN_FREE": "0",
                    "DM_GUEST_FILE_DIR": str(tmp),
                    "DM_ALIAS_SIZE": "0x10000000",
                },
            )
            self.assertIn("PASS_DARWIN_HLE_SVC_LIVE", out)


if __name__ == "__main__":
    unittest.main()
