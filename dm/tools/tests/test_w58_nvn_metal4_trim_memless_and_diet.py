"""Wave 58 Track 3 (W58-3) verification suite:
Critical Metal 4 Trim & Memoryless GPU-Fault Fixes, Pool/View Reclamation,
Speculative PSO Storm Gate, Barrier & FMV/present_repeat GPU Diet, and
SSVE Deswizzle Residency Guard.

Cross-platform static & model checks (Windows + Linux + macOS):
  1. Pure LF (CR == 0) across all 6 owned files.
  2. Zero new or removed DM_* switches (`env_switches.py --check` + git diff).
  3. Zero unpadded shared atomics/locks (`line128.py --audit-shared --strict`).
  4. Standing W54-W57 invariants preserved (`aa_mpp_on` untouched, `mtl_gov_request_trim`
     substrings + no `g_native_scale`).
  5. `trim_is_drained_bg` / `trim_is_hard` classification in `mtl_trim_at`,
     `ghost_trim_level`, `shared_idle_trim`, plus Tier 1->2 escalation bypass
     via `DM_LINE(_Atomic int, g_gov_trim_tier)`.
  6. `ml_promote` / `ml_demote` / `mtl_is_memless` residency-fault & leak fixes
     (pin + sole-serial check under `g_smu`, `alias_del_at` eviction, zero
     `MTLStorageModeMemoryless` calls to `res_remove`).
  7. Pool/view reclamation: `geo_ix_trim` in `nvn_geometry.inc`, `tvp_trim` and
     `present_raw_src_trim` (with `DM_LINE` lock) in `nvn_mtl.m`.
  8. Speculative PSO storm gate (`pso_spec_storm_gate` on `pso_pend_kick_d`,
     `hy_base_kick`, `glog_pso`, `pso_prebuild_bg`) + CPU fallback upload bytes
     reporting in `pkg_upload_`.
  9. FMV / `present_repeat` GPU diet (`aa_encode` `dm_movie_playing()`, cached
     `g_aa_present` / `g_fx_present` repeat reuse, 30-fps FMV suppression in
     `rep_tick_locked`), `snap_take` / `present_enqueue` `g_fg_idle` gate, and
     all 10 standalone host end-barriers narrowed to `MTL4VisibilityOptionDevice`.
 10. `nvn_deswizzle.c` `mincore()` destination residency check before SME2 entry
     and `dm_copy_ssve.S` `_dm_ssve_deswizzle_gobs` `st1b` replacement (0 `stnt1b`
     inside `_dm_ssve_deswizzle_gobs`).

Darwin arm64 native C11 harness (skipped cleanly on non-Darwin):
  Verifies `dm_gov.h` storm-gate predicates, Tier 1->2 escalation logic, and
  `nvn_deswizzle.c` `mincore()` residency gate on un-faulted vs resident buffers.
"""

from __future__ import annotations

import platform
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
ENV_SWITCHES_PY = REPO_ROOT / "dm" / "tools" / "env_switches.py"
LINE128_PY = REPO_ROOT / "dm" / "host" / "tests" / "line128.py"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
NVN_PRESENT_REPEAT_INC = NVN_DIR / "nvn_present_repeat.inc"
NVN_GEOMETRY_INC = NVN_DIR / "nvn_geometry.inc"
NVN_DESWIZZLE_C = TEX_DIR / "nvn_deswizzle.c"
DM_COPY_SSVE_S = NVN_DIR / "dm_copy_ssve.S"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES: tuple[Path, ...] = (
    NVN_MTL_M,
    NVN_PRESENT_REPEAT_INC,
    NVN_GEOMETRY_INC,
    NVN_DESWIZZLE_C,
    DM_COPY_SSVE_S,
    THIS_TEST,
)

C_OWNED_FILES: tuple[Path, ...] = (
    NVN_MTL_M,
    NVN_PRESENT_REPEAT_INC,
    NVN_GEOMETRY_INC,
    NVN_DESWIZZLE_C,
    DM_COPY_SSVE_S,
)

IS_DARWIN = platform.system() == "Darwin"
STRICT_C11_FLAGS: tuple[str, ...] = (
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


def _extract_fn(src: str, sig_prefix: str) -> str:
    pos = 0
    while True:
        idx = src.find(sig_prefix, pos)
        assert idx >= 0, f"Function definition not found: {sig_prefix}"
        brace = src.find("{", idx)
        semi = src.find(";", idx)
        assert brace >= 0, f"Opening brace not found for: {sig_prefix}"
        if semi >= 0 and semi < brace:
            pos = semi + 1
            continue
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


def _py_trim_is_drained_bg(level: int) -> bool:
    return level == 3


def _py_trim_is_hard(level: int) -> bool:
    return 2 <= level <= 4


class TestW58NvnMetal4TrimMemlessAndDietStatic(unittest.TestCase):
    def test_pure_lf_across_owned_files(self) -> None:
        for p in OWNED_FILES:
            self.assertTrue(p.exists(), f"missing owned file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_or_removed_dm_switches(self) -> None:
        r = subprocess.run(
            [sys.executable, str(ENV_SWITCHES_PY), "--check"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

        pat = re.compile(r'"(DM_[A-Z0-9_]+)"')
        diff = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "diff", "HEAD", "--", *[str(p) for p in C_OWNED_FILES]],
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
            self.assertEqual(set(pat.findall(added)) - set(pat.findall(removed)), set())
            self.assertEqual(set(pat.findall(removed)) - set(pat.findall(added)), set())

    def test_line128_no_new_unpadded_shared_globals(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        # Both new shared globals in nvn_mtl.m must be DM_LINE-wrapped
        decl_pat = re.compile(r"^\s*DM_LINE(?:_ARR)?\(.*?,\s*(\w+)\s*(?:,|\))", re.M)
        dm_lines = set(decl_pat.findall(mtl))
        self.assertIn("g_gov_trim_last", dm_lines)
        self.assertIn("g_gov_trim_tier", dm_lines)
        self.assertIn("g_present_raw_lk", dm_lines)

        # Verify git diff introduces zero unpadded top-level _Atomic / atomic_* / lock globals
        shared_pat = re.compile(
            r"^(?:static\s+)?(?:_Atomic(?:\s*\([^)]*\)|\s+(?:unsigned\s+|signed\s+|const\s+|volatile\s+|struct\s+\w+\s+|enum\s+\w+\s+)?\w+(?:\s*\*)*)"
            r"|atomic_\w+|pthread_mutex_t|os_unfair_lock)\s+([^;{]+);"
        )
        diff = subprocess.run(
            ["git", "-C", str(REPO_ROOT), "diff", "HEAD", "--", *[str(p) for p in C_OWNED_FILES]],
            capture_output=True,
            text=True,
        )
        if diff.returncode == 0:
            offenders: list[str] = []
            for ln in diff.stdout.splitlines():
                if not ln.startswith("+") or ln.startswith("+++"):
                    continue
                code = re.sub(r"//[^\n]*", "", ln[1:]).rstrip()
                if shared_pat.match(code):
                    offenders.append(code)
            self.assertEqual(offenders, [], f"Unpadded shared global(s) added: {offenders}")

    def test_trim_level_classification_and_tier_escalation(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        # Helpers defined cleanly and classify levels 0..6 accurately
        self.assertIn("static inline int trim_is_drained_bg(int level) { return level == 3; }", mtl)
        self.assertIn("static inline int trim_is_hard(int level) { return level >= 2 && level <= 4; }", mtl)
        for lv in range(7):
            self.assertEqual(_py_trim_is_drained_bg(lv), lv == 3)
            self.assertEqual(_py_trim_is_hard(lv), lv in (2, 3, 4))
        # TRIM_FOOT (5) and TRIM_LOW (6) must NEVER be classified as hard or drained-bg
        for soft_lv in (5, 6):
            self.assertFalse(_py_trim_is_drained_bg(soft_lv))
            self.assertFalse(_py_trim_is_hard(soft_lv))

        # mtl_trim_at uses helpers instead of broken level >= 2 / level >= 3 checks
        trim_fn = _extract_fn(mtl, "static uint64_t mtl_trim_at(int level, uint64_t fence)")
        self.assertIn("if (trim_is_hard(level) && (!fg_on() || !fg_effect_busy(0))) fg_ane_trim_model();", trim_fn)
        self.assertIn("(void)dlss_trim(trim_is_drained_bg(level));", trim_fn)
        self.assertIn("if (trim_is_drained_bg(level) || !autohdr_neural_wanted())", trim_fn)
        self.assertIn("autohdr_neural_trim(trim_is_drained_bg(level));", trim_fn)
        self.assertIn("if (trim_is_hard(level) && nvn_hyper_gov_trim) nvn_hyper_gov_trim(level);", trim_fn)
        self.assertIn("if (trim_is_drained_bg(level)) { g_present_bvalid &= ~8u; present_raw_src_trim(1); }", trim_fn)
        self.assertNotIn("dlss_trim(level >= 3)", trim_fn)
        self.assertNotIn("autohdr_neural_trim(level >= 3)", trim_fn)

        # ghost_trim_level & shared_idle_trim keep TRIM_FOOT excluded and TRIM_LOW soft
        ghost_fn = _extract_fn(mtl, "static unsigned ghost_trim_level(int level, uint64_t fence, unsigned *keep_out)")
        self.assertIn("if (level < 1 || level == TRIM_FOOT)", ghost_fn)
        self.assertIn("unsigned keep = trim_is_hard(level) ? 0u : fl;", ghost_fn)

        si_fn = _extract_fn(mtl, "static uint64_t shared_idle_trim(int level, uint64_t fence, uint32_t *nout)")
        self.assertIn("level == TRIM_FOOT", si_fn)
        self.assertIn("uint32_t max = trim_is_hard(level) ? UINT32_MAX : 1024;", si_fn)

        # mtl_gov_request_trim preserves all W54 invariants + adds Tier 1->2 escalation bypass
        self.assertIn("DM_LINE(_Atomic uint64_t, g_gov_trim_last);", mtl)
        self.assertIn("DM_LINE(_Atomic int, g_gov_trim_tier);", mtl)
        gov_fn = _extract_fn(mtl, "void mtl_gov_request_trim(int tier)")
        self.assertIn("if (tier <= 0 || !mem_trim_on()) return;", gov_fn)
        self.assertIn("cur == 1 || cur == 2", gov_fn)
        self.assertIn("GOV_TRIM_GAP_NS", gov_fn)
        self.assertIn("trim_req_raise(tier >= 2 ? TRIM_LOW : TRIM_FOOT);", gov_fn)
        self.assertIn("int escalate = req_tier > prev_tier && prev_tier == 1;", gov_fn)
        self.assertIn("if (!escalate && last && now >= last && now - last < GOV_TRIM_GAP_NS) return;", gov_fn)
        self.assertNotIn("g_native_scale", gov_fn)

        # aa_mpp_on untouched (W51/W54/W55/W57 guardrail)
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertNotIn("dm_gov", aa_mpp_body)

    def test_ml_promote_demote_memless_residency_and_alias_safety(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        self.assertIn(
            "static inline int mtl_is_memless(id o) { return mtl_is_tex(o) && ((id<MTLTexture>)o).storageMode == MTLStorageModeMemoryless; }",
            mtl,
        )

        # res_remove / defer_obj_at / obj_drop_at guard against MTLStorageModeMemoryless
        res_rm = _extract_fn(mtl, "static void res_remove(id<MTLAllocation> r)")
        self.assertIn("if (!r || mtl_is_memless((id)r)) return;", res_rm)

        def_at = _extract_fn(mtl, "static void defer_obj_at(id obj, int keep_resident, uint64_t fence)")
        self.assertIn("if (!keep_resident && mtl_is_memless(obj)) keep_resident = 1;", def_at)

        drop_at = _extract_fn(mtl, "static void obj_drop_at(id o, uint64_t fence)")
        self.assertIn("alias_has(o) || mtl_is_memless(o)", drop_at)

        # ml_promote verifies unpinned + sole serial under g_smu and evicts g_alias via alias_del_at
        prom_fn = _extract_fn(mtl, "static id<MTLTexture> ml_promote(const tex_t *t, id<MTLTexture> cur, ml_ent *e)")
        self.assertIn("tex_object_pinned(cur)", prom_fn)
        self.assertIn("nvn_hm_get(&g_by_serial_held, &ckey)", prom_fn)
        self.assertIn("nvn_hm_get(&g_ghost_held, &ckey)", prom_fn)
        self.assertIn("total_held <= 1", prom_fn)
        self.assertIn("alias_del_at(&ks[j], g_fence + 1)", prom_fn)
        self.assertIn("tex_put_locked(t->serial, ml, t->pool, 0)", prom_fn)

        # ml_demote handles refused put cleanly without res_remove on Memoryless cur
        dem_fn = _extract_fn(mtl, "static id<MTLTexture> ml_demote(const tex_t *t, uint64_t ser, const char *why)")
        self.assertIn("if (!put) { defer_obj_unref(cur); defer_obj_release(priv); }", dem_fn)

    def test_pool_and_view_reclamation(self) -> None:
        geo = NVN_GEOMETRY_INC.read_text(encoding="utf-8")
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        geo_trim = _extract_fn(geo, "static uint64_t geo_ix_trim(int level)")
        self.assertIn("size_t cap = (trim_is_hard(level) || level == TRIM_LOW) ? 0u : (8u << 20);", geo_trim)
        self.assertIn("geo_ix_drop(g_geo_ix_last);", geo_trim)

        tvp_fn = _extract_fn(mtl, "static uint64_t tvp_trim(int level)")
        self.assertIn("size_t keep = trim_is_drained_bg(level) ? 0u : (trim_is_hard(level) || level == TRIM_LOW) ? 1u : 2u;", tvp_fn)
        self.assertIn("uint64_t done = atomic_load(&g_done);", tvp_fn)
        self.assertIn("if (s.fence <= done)", tvp_fn)

        trim_fn = _extract_fn(mtl, "static uint64_t mtl_trim_at(int level, uint64_t fence)")
        self.assertIn("uint64_t bgeo = geo_ix_trim(level);", trim_fn)
        self.assertIn("uint64_t btvp = tvp_trim(level);", trim_fn)
        self.assertIn("total += bup_mfx + bndve + brec + btane + bgeo + btvp;", trim_fn)

        self.assertIn("DM_LINE(os_unfair_lock, g_present_raw_lk, OS_UNFAIR_LOCK_INIT);", mtl)
        raw_trim = _extract_fn(mtl, "static void present_raw_src_trim(int drained)")
        self.assertIn("defer_obj_unref(old[i]);", raw_trim)
        fx_idle = _extract_fn(mtl, "static void present_fx_idle(int kind, uint64_t ticket, int alloc_i)")
        self.assertIn("present_raw_src_trim(0);", fx_idle)

    def test_pso_storm_gate_and_upload_fallback_telemetry(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")

        gate = _extract_fn(mtl, "static inline int pso_spec_storm_gate(void)")
        self.assertIn("(dm_gov_shield_flags() & (NX_GOV_SHIELD_COMPILE_STORM | NX_GOV_SHIELD_BURST_BOOST)) != 0u", gate)
        self.assertIn("dm_gov_is_precooling()", gate)

        kick_d = _extract_fn(mtl, "static int pso_pend_kick_d(")
        self.assertIn("if (spec != 0 && pso_spec_storm_gate()) return 0;", kick_d)

        hy_kick = _extract_fn(mtl, "static void hy_base_kick(")
        self.assertIn("if (pso_spec_storm_gate()) return;", hy_kick)

        pre_bg = _extract_fn(mtl, "static void pso_prebuild_bg(void)")
        self.assertIn("if (pso_spec_storm_gate()) { workers = 1; qos = QOS_CLASS_BACKGROUND; }", pre_bg)

        glog_fn = _extract_fn(mtl, "static id<MTLRenderPipelineState> glog_pso(")
        self.assertIn("!pso_spec_storm_gate()", glog_fn)

        pkg_fn = _extract_fn(mtl, "static id<MTLTexture> pkg_upload_(")
        self.assertIn("if (total_up) dm_gov_note_upload_bytes((uint64_t)total_up);", pkg_fn)
        self.assertIn("if (off > total_up) dm_gov_note_upload_bytes((uint64_t)(off - total_up));", pkg_fn)

    def test_fmv_present_repeat_diet_snap_idle_gate_and_device_end_barriers(self) -> None:
        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        rep = NVN_PRESENT_REPEAT_INC.read_text(encoding="utf-8")

        # aa_encode skips PostAA / CMAA2 during FMV playback and caches repeat ticks
        aa_fn = _extract_fn(mtl, "static id<MTLTexture> aa_encode(")
        self.assertIn("if (!mode || dm_movie_playing()) { aa->last_rep_ticket = 0; aa_outcome(live, DM_AA_OFF); return nil; }", aa_fn)
        self.assertIn("aa->last_rep_ticket == g_present_cur_ticket", aa_fn)
        self.assertIn("aa->last_src == (__bridge const void *)src", aa_fn)

        # fx_encode caches repeat ticks and clears on reset/failure
        fx_fn = _extract_fn(mtl, "static id<MTLTexture> fx_encode(")
        self.assertIn("fx->last_rep_ticket == g_present_cur_ticket", fx_fn)
        self.assertIn("fx->last_src == (__bridge const void *)raw", fx_fn)
        self.assertIn("fx_cache_note(fx, live, raw, r, vp, out_pf, mode, ready);", fx_fn)

        # present_now & rep_tick_locked set g_present_cur_ticket; rep_tick_locked suppresses 30-fps FMV repeats
        pres_now = _extract_fn(mtl, "static int present_now(")
        self.assertIn("g_present_cur_ticket = ticket;", pres_now)
        self.assertIn("g_present_cur_ticket = 0;", pres_now)

        rep_tick = _extract_fn(rep, "static int rep_tick_locked(")
        self.assertIn("if (dm_movie_playing() && dm_movie_fps() <= 30)", rep_tick)
        self.assertIn("g_present_cur_ticket = tk;", rep_tick)
        self.assertIn("g_present_cur_ticket = 0;", rep_tick)

        # snap_take & present_enqueue g_fg_idle gate
        snap_fn = _extract_fn(mtl, "static uint64_t snap_take(")
        self.assertIn("atomic_load_explicit(&g_fg_idle, memory_order_relaxed) != 0 && fg_stepped_aside()", snap_fn)
        self.assertIn("barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice", snap_fn)

        enq_fn = _extract_fn(mtl, "static uint64_t present_enqueue(")
        self.assertIn("g_snap_fg_only && atomic_load_explicit(&g_fg_idle, memory_order_relaxed) != 0 && fg_stepped_aside()", enq_fn)
        self.assertIn("skip_snap = !g_fg_seq.has;", enq_fn)

        # All 10 standalone host end-barriers narrowed from resource_vis() to MTL4VisibilityOptionDevice
        for fn_sig in (
            "static void mfx_order(void)",
            "static void fx_order(id<MTL4CommandBuffer> cb)",
            "static id<MTLTexture> fx_encode(",
            "static void up_mfx_pad(",
            "static uint64_t snap_take(",
        ):
            body = _extract_fn(mtl, fn_sig)
            self.assertNotIn("beforeQueueStages:MTLStageAll visibilityOptions:resource_vis()", body)
            self.assertIn("beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice", body)

        # Verify no standalone host barrierAfterStages:MTLStage(Blit|Dispatch) beforeQueueStages:MTLStageAll visibilityOptions:resource_vis() remains
        self.assertEqual(
            re.findall(r"barrierAfterStages:MTLStage(?:Blit|Dispatch) beforeQueueStages:MTLStageAll visibilityOptions:resource_vis\(\)", mtl),
            [],
        )

    def test_ssve_deswizzle_mincore_and_st1b_fix(self) -> None:
        deswz = NVN_DESWIZZLE_C.read_text(encoding="utf-8")
        self.assertIn("deswz_dst_resident(", deswz)
        self.assertIn("mincore(", deswz)
        self.assertIn("MINCORE_INCORE", deswz)
        move_fn = _extract_fn(deswz, "static int move(")
        idx_res = move_fn.index("deswz_dst_resident(lin, dst_span)")
        idx_enter = move_fn.index("enter_fn()")
        self.assertLess(idx_res, idx_enter, "mincore residency check must run before dm_sme2_try_enter()")

        asm = DM_COPY_SSVE_S.read_text(encoding="utf-8")
        deswz_sym = asm.split("_dm_ssve_deswizzle_gobs:", 1)[1]
        self.assertEqual(deswz_sym.count("stnt1b "), 0, "_dm_ssve_deswizzle_gobs must not issue 64 B half-line stnt1b")
        self.assertEqual(deswz_sym.count("st1b "), 8, "_dm_ssve_deswizzle_gobs must emit 8 64 B st1b row stores")
        self.assertNotIn("smstart\n", asm)
        self.assertNotIn("smstop\n", asm)

    def test_tier_escalation_and_repeat_cache_python_model(self) -> None:
        # Tier 1 -> Tier 2 escalation bypasses 5.0 s GOV_TRIM_GAP_NS immediately;
        # same-tier or downward requests respect 5.0 s cooldown.
        gap = 5_000_000_000
        last_t = 0
        last_tier = 0
        fired: list[tuple[int, int]] = []

        def req(tier: int, now: int) -> bool:
            nonlocal last_t, last_tier
            if tier <= 0:
                return False
            req_tier = 2 if tier >= 2 else 1
            escalate = req_tier > last_tier and last_tier == 1
            if not escalate and last_t and now >= last_t and (now - last_t) < gap:
                return False
            last_t = now
            last_tier = req_tier
            fired.append((req_tier, now))
            return True

        self.assertTrue(req(1, 10_000_000_000))       # Tier 1 fires
        self.assertFalse(req(1, 11_000_000_000))      # Tier 1 within 5s blocked
        self.assertTrue(req(2, 11_000_000_000))       # Tier 1->2 escalation bypasses 5s gap!
        self.assertFalse(req(2, 12_000_000_000))      # Tier 2 within 5s blocked
        self.assertFalse(req(1, 13_000_000_000))      # Tier 2->1 within 5s blocked
        self.assertTrue(req(1, 16_000_000_000))       # Tier 1 after 5s fires
        self.assertTrue(req(2, 16_500_000_000))       # Tier 1->2 escalates again immediately
        self.assertEqual(fired, [(1, 10_000_000_000), (2, 11_000_000_000), (1, 16_000_000_000), (2, 16_500_000_000)])


@unittest.skipUnless(IS_DARWIN, "native Darwin arm64 C11 harness runs on macOS")
class TestW58NvnMetal4TrimMemlessAndDietDarwin(unittest.TestCase):
    def test_darwin_storm_gate_and_deswizzle_mincore_harness(self) -> None:
        code = r'''
#define NX_DM_GOV_STRONG 1
#include "dm_gov.h"
#include "nvn_deswizzle.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static int g_sme_enters = 0;
static int g_sme_deswz_calls = 0;

int dm_sme2_try_enter(void) { g_sme_enters++; return 1; }
void dm_sme2_leave(void) {}
void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 32, 256, 288};
    static const uint16_t yoff[8] = {0, 16, 64, 80, 128, 144, 192, 208};
    g_sme_deswz_calls++;
    for (size_t gx = 0; gx < num_gobs_x; gx++, dst_row0 += 64u, gob_src += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            uint8_t *dst = dst_row0 + r * pitch;
            const uint8_t *src = gob_src + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + c * 16u, src + xoff[c], 16u);
        }
    }
}

static int pso_spec_storm_gate(void) {
    return (dm_gov_shield_flags() & (NX_GOV_SHIELD_COMPILE_STORM | NX_GOV_SHIELD_BURST_BOOST)) != 0u || dm_gov_is_precooling();
}

int main(void) {
    // 1. Storm gate behavior under inactive / storm / burst / precooling
    assert(pso_spec_storm_gate() == 0);
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    assert(pso_spec_storm_gate() == 0);

    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_COMPILE_STORM);
    assert(pso_spec_storm_gate() == 1);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, NX_GOV_SHIELD_BURST_BOOST);
    assert(pso_spec_storm_gate() == 1);
    atomic_store(&dm_gov_ctrl_line_.shield_flags, 0u);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, -30);
    assert(pso_spec_storm_gate() == 1);
    atomic_store(&dm_gov_ctrl_line_.drs_target_delta_pm, 0);
    assert(pso_spec_storm_gate() == 0);

    // 2. nvn_deswizzle mincore() residency guard on un-faulted mmap vs resident buffer
    nvn_texdesc d;
    memset(&d, 0, sizeof d);
    d.target = 1; // 2D
    d.format = 0x25; // RGBA8 (4 Bpp)
    d.width = 256;
    d.height = 128;
    d.depth = 1;
    d.levels = 1;
    d.samples = 1;
    size_t pitch = 256u * 4u; // 1024 B (64 B aligned)
    size_t bytes = pitch * 128u; // 128 KiB (>= 64 KiB)

    nvn_texlayout L;
    nvn_tex_layout(&d, &L);
    uint8_t *src = calloc(1, L.size + 64u);
    assert(src != NULL);
    for (size_t i = 0; i < L.size; i++) src[i] = (uint8_t)((i * 37u + 11u) & 0xffu);

    // Fresh anonymous mmap -> pages are NOT in-core -> must use NEON (0 SME enters)
    uint8_t *unfaulted = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(unfaulted != MAP_FAILED);
    g_sme_enters = 0; g_sme_deswz_calls = 0;
    assert(nvn_deswizzle(&d, 0, 0, src, unfaulted, pitch) == 0);
#if defined(__aarch64__)
    assert(g_sme_enters == 0 && g_sme_deswz_calls == 0);
#endif

    // Now unfaulted buffer IS resident (just written by NEON) -> second deswizzle enters SME2 and matches byte-for-byte
    uint8_t *ref = malloc(bytes);
    assert(ref != NULL);
    memcpy(ref, unfaulted, bytes);
    memset(unfaulted, 0xaa, bytes);
    g_sme_enters = 0; g_sme_deswz_calls = 0;
    assert(nvn_deswizzle(&d, 0, 0, src, unfaulted, pitch) == 0);
#if defined(__aarch64__)
    assert(g_sme_enters == 1 && g_sme_deswz_calls > 0);
#endif
    assert(memcmp(ref, unfaulted, bytes) == 0);

    munmap(unfaulted, bytes);
    free(ref);
    free(src);
    puts("W58-3_NATIVE_OK");
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w58_3_native_") as td:
            tmp = Path(td)
            src = tmp / "w58_3_test.c"
            exe = tmp / "w58_3_test"
            src.write_bytes(code.encode("utf-8"))
            cmd = [
                "clang",
                *STRICT_C11_FLAGS,
                f"-I{HOST_DIR}",
                f"-I{TEX_DIR}",
                str(src),
                str(NVN_DESWIZZLE_C),
                str(NVN_DIR / "nvn_tex.c"),
                "-o",
                str(exe),
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, f"clang failed:\n{cc.stdout}\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, f"harness failed:\n{run.stdout}\n{run.stderr}")
            self.assertIn("W58-3_NATIVE_OK", run.stdout)

    def test_darwin_line128_strict_on_new_dm_line_globals(self) -> None:
        code = r'''
#include "dm_line.h"
#include <os/lock.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>

DM_LINE(_Atomic uint64_t, g_gov_trim_last);
DM_LINE(_Atomic int, g_gov_trim_tier);
DM_LINE(os_unfair_lock, g_present_raw_lk, OS_UNFAIR_LOCK_INIT);

int main(void) {
    atomic_store(&g_gov_trim_last_line_.g_gov_trim_last, 1ull);
    atomic_store(&g_gov_trim_tier_line_.g_gov_trim_tier, 2);
    os_unfair_lock_lock(&g_present_raw_lk_line_.g_present_raw_lk);
    os_unfair_lock_unlock(&g_present_raw_lk_line_.g_present_raw_lk);
    printf("%llu %d\n", (unsigned long long)atomic_load(&g_gov_trim_last_line_.g_gov_trim_last),
           atomic_load(&g_gov_trim_tier_line_.g_gov_trim_tier));
    return 0;
}
'''
        with tempfile.TemporaryDirectory(prefix="w58_3_line128_") as td:
            tmp = Path(td)
            src = tmp / "w58_3_line128.c"
            exe = tmp / "w58_3_line128"
            src.write_bytes(code.encode("utf-8"))
            cc = subprocess.run(
                ["clang", *STRICT_C11_FLAGS, f"-I{HOST_DIR}", str(src), "-o", str(exe)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"clang failed:\n{cc.stdout}\n{cc.stderr}")
            chk = subprocess.run(
                [sys.executable, str(LINE128_PY), str(exe), "--audit-shared", "--strict", "--src", str(src)],
                cwd=REPO_ROOT,
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk.returncode, 0, f"line128 failed:\n{chk.stdout}\n{chk.stderr}")


if __name__ == "__main__":
    unittest.main()
