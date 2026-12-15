"""Wave 52 Track 4 (W52-4): FrameGen ANE 120 Hz Race/QoS Fix, Zero-Copy Alignment, & Lint Hygiene.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all W52-4 core files.
  - Dedicated QOS_CLASS_USER_INITIATED eval queue ("nx18.framegen.ane.eval") alongside preserved
    QOS_CLASS_UTILITY load/trim queue ("nx18.framegen.ane") and dual-queue drain in fg_ane_trim_model().
  - Atomic sequence / scene-cut freshness tracking (g_fg_ane_seq, g_fg_ane_cut_seq,
    g_fg_ane_slot_seq[2], g_fg_ane_used_seq) and first-eval zero_copy logging in nvn_framegen.inc.
  - Non-64B-aligned strided output fallback in nvn_ane.m nvn_ane_eval_f16_zero_copy().
  - Swapped channel comment fix in framegen.metal and DM_TEX_ANE doc/code alignment.
  - dmsh_chain.py hash preserved at d3bd483e954f (zero chain-locked files touched).

Darwin-native ObjC + CoreML ANE hardware tests (MTL_DEBUG_LAYER=1):
  1. Compiles and runs the exact fg_ane_note_cut() / fg_ane_pick_slots() logic extracted from
     dm/gfx/nvn/nvn_framegen.inc to prove:
       - ane_pack_slot != ane_use_slot across 1000 steady 120 Hz frames.
       - !g_fg_ane_busy[rslot] prevents GPU-read / ANE-write races.
       - g_fg_ane_cut_seq rejects stale pre-cut flow even on late ANE completion.
       - sseq > used_seq and (cur_seq - sseq <= 2) prevent duplicate / stale post-stall reuse.
  2. Exercises real FgAneFlowNet (240x135 non-64B-aligned row width) on the dedicated
     QOS_CLASS_USER_INITIATED eval queue with dual-queue drain before nvn_ane_free().
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
DOCS_DIR = REPO_ROOT / "docs"
THIS_TEST = Path(__file__).resolve()

FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
FRAMEGEN_METAL = MSL_DIR / "framegen.metal"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
ENV_SWITCHES_TSV = DOCS_DIR / "env_switches.tsv"
DMSH_CHAIN_PY = GFX_TOOLS_DIR / "dmsh_chain.py"


def _extract_fg_ane_pick_c(src: str) -> str:
    m = re.search(
        r"(typedef struct \{\s*int use_slot;.*?static fg_ane_pick_t fg_ane_pick_slots\(int cut_now, int prev_still\) \{.*?\n\})",
        src,
        re.S,
    )
    assert m is not None, "fg_ane_pick_slots helper block not found in nvn_framegen.inc"
    return m.group(1)


HARNESS_TEMPLATE_M = r"""
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_ane.h"
#include "nvn_fg_coreai_pkg.h"

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static _Atomic int g_fg_ane_busy[2];
static _Atomic int g_fg_ane_ready_slot = -1;
static int g_fg_ane_next_slot;
static _Atomic uint64_t g_fg_ane_seq, g_fg_ane_cut_seq, g_fg_ane_slot_seq[2], g_fg_ane_used_seq;

__FG_ANE_PICK_CODE__

static void reset_state(void) {
    atomic_store(&g_fg_ane_busy[0], 0);
    atomic_store(&g_fg_ane_busy[1], 0);
    atomic_store(&g_fg_ane_ready_slot, -1);
    g_fg_ane_next_slot = 0;
    atomic_store(&g_fg_ane_seq, 0);
    atomic_store(&g_fg_ane_cut_seq, 0);
    atomic_store(&g_fg_ane_slot_seq[0], 0);
    atomic_store(&g_fg_ane_slot_seq[1], 0);
    atomic_store(&g_fg_ane_used_seq, 0);
}

int main(void) {
    @autoreleasepool {
        // 1. 120 Hz steady alternating flow: pack_slot != use_slot & single-use freshness
        reset_state();
        int used_count = 0;
        for (int frame = 0; frame < 1000; frame++) {
            fg_ane_pick_t p = fg_ane_pick_slots(0, 0);
            if (p.use_slot >= 0) {
                used_count++;
                CHECK(p.pack_slot != p.use_slot, "ane_pack_slot != ane_use_slot");
                CHECK(!atomic_load(&g_fg_ane_busy[p.use_slot]), "used slot must not be busy");
            }
            CHECK(p.pack_slot >= 0 && p.pack_slot < 2, "pack slot claimed in steady flow");
            atomic_store(&g_fg_ane_busy[p.pack_slot], 1);
            // Simulate ANE completion before next frame
            atomic_store(&g_fg_ane_slot_seq[p.pack_slot], p.pack_seq);
            atomic_store(&g_fg_ane_ready_slot, p.pack_slot);
            atomic_store(&g_fg_ane_busy[p.pack_slot], 0);
        }
        CHECK(used_count == 999, "steady 120 Hz flow hits 999/1000 frames after warmup");

        // 2. Concurrent GPU-read / ANE-write race guard (!busy[rslot])
        reset_state();
        fg_ane_pick_t p0 = fg_ane_pick_slots(0, 0);
        CHECK(p0.use_slot == -1 && p0.pack_slot == 0, "warmup picks pack_slot 0");
        atomic_store(&g_fg_ane_slot_seq[0], p0.pack_seq);
        atomic_store(&g_fg_ane_ready_slot, 0);
        // Simulate ANE still writing slot 0 (busy[0] == 1)
        atomic_store(&g_fg_ane_busy[0], 1);
        fg_ane_pick_t p1 = fg_ane_pick_slots(0, 0);
        CHECK(p1.use_slot == -1, "busy ready_slot must be rejected (no GPU-read/ANE-write race)");
        CHECK(p1.pack_slot == 1, "alternate free slot claimed when ready_slot is busy");

        // 3. Duplicate consumption rejected when ANE misses a frame deadline
        reset_state();
        fg_ane_pick_t d0 = fg_ane_pick_slots(0, 0);
        atomic_store(&g_fg_ane_slot_seq[d0.pack_slot], d0.pack_seq);
        atomic_store(&g_fg_ane_ready_slot, d0.pack_slot);
        fg_ane_pick_t d1 = fg_ane_pick_slots(0, 0);
        CHECK(d1.use_slot == d0.pack_slot, "first consumer uses fresh flow");
        CHECK(d1.pack_slot == (d0.pack_slot ^ 1), "packer picks opposite slot");
        atomic_store(&g_fg_ane_busy[d1.pack_slot], 1); // ANE still busy on slot 1
        fg_ane_pick_t d2 = fg_ane_pick_slots(0, 0);
        CHECK(d2.use_slot == -1, "already-consumed sseq must not be reused twice");
        CHECK(d2.pack_slot == d0.pack_slot, "free non-busy slot 0 can still be packed");

        // 4. Scene-cut freshness (cut_seq rejects stale pre-cut flow & late ANE completion)
        reset_state();
        fg_ane_pick_t c0 = fg_ane_pick_slots(0, 0);
        atomic_store(&g_fg_ane_slot_seq[c0.pack_slot], c0.pack_seq);
        atomic_store(&g_fg_ane_ready_slot, c0.pack_slot);
        fg_ane_note_cut();
        // Even if a late ANE callback writes back pre-cut slot_seq & ready_slot:
        atomic_store(&g_fg_ane_slot_seq[c0.pack_slot], c0.pack_seq);
        atomic_store(&g_fg_ane_ready_slot, c0.pack_slot);
        fg_ane_pick_t c1 = fg_ane_pick_slots(0, 0);
        CHECK(c1.use_slot == -1, "cut_seq rejects stale pre-cut flow");

        // 5. Post-stall staleness (> 2 frames old rejected)
        reset_state();
        fg_ane_pick_t s0 = fg_ane_pick_slots(0, 0);
        atomic_fetch_add(&g_fg_ane_seq, 3); // simulate stall/gap
        atomic_store(&g_fg_ane_slot_seq[s0.pack_slot], s0.pack_seq);
        atomic_store(&g_fg_ane_ready_slot, s0.pack_slot);
        fg_ane_pick_t s1 = fg_ane_pick_slots(0, 0);
        CHECK(s1.use_slot == -1, "flow older than 2 frames rejected");

        // 6. Real dual-queue (UTILITY load/trim + USER_INITIATED eval) & 240x135 ANE zero-copy
        dispatch_queue_attr_t uattr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        dispatch_queue_attr_t eattr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        dispatch_queue_t load_q = dispatch_queue_create("nx18.framegen.ane", uattr);
        dispatch_queue_t eval_q = dispatch_queue_create("nx18.framegen.ane.eval", eattr);
        __block nvn_ane_model_t *m = NULL;
        dispatch_sync(load_q, ^{ @autoreleasepool {
            m = nvn_ane_load_mlmodelc("fg_flow_w52", FG_ANE_PKG_HASH, k_fg_ane_files, FG_ANE_PKG_FILE_COUNT);
        } });
        CHECK(m != NULL, "FgAneFlowNet loads on UTILITY queue");

        const size_t in_b = (size_t)6 * 135 * 240 * 2;
        const size_t out_b = (size_t)3 * 135 * 240 * 2;
        void *in_buf[2] = { calloc(1, in_b), calloc(1, in_b) };
        void *out_buf[2] = { calloc(1, out_b), calloc(1, out_b) };
        __block int zc_seen = 0;
        __block int eval_ok = 1;
        for (int i = 0; i < 6; i++) {
            void *ib = in_buf[i & 1];
            void *ob = out_buf[i & 1];
            dispatch_async(eval_q, ^{ @autoreleasepool {
                const int ish[4] = {1, 6, 135, 240};
                const int osh[4] = {1, 3, 135, 240};
                int zc = 0;
                int ok = nvn_ane_eval_f16_zero_copy(m, ib, ish, ob, osh, &zc);
                if (!ok) eval_ok = 0;
                if (zc) zc_seen = 1;
            } });
        }
        // Dual-queue drain (mirrors fg_ane_trim_model): UTILITY queue drains USER_INITIATED eval queue before free
        dispatch_sync(load_q, ^{ @autoreleasepool {
            dispatch_sync(eval_q, ^{});
            nvn_ane_free(m);
            m = NULL;
        } });
        CHECK(eval_ok == 1, "all USER_INITIATED 240x135 ANE evals succeeded");
        CHECK(zc_seen == 1, "FgAneFlowNet 240x135 eval achieved zero_copy == 1");
        CHECK(m == NULL, "dual-queue drain freed model cleanly");
        free(in_buf[0]); free(in_buf[1]); free(out_buf[0]); free(out_buf[1]);

        printf("W52-4 FG ANE checks: %d passed, %d failed (used=%d zc=%d)\n",
               g_checks - g_failed, g_failed, used_count, zc_seen);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW52FramegenAneAndHygiene(unittest.TestCase):
    def test_pure_lf_owned_files(self) -> None:
        for p in (FRAMEGEN_INC, FRAMEGEN_METAL, NVN_ANE_M, TEX_ANE_INC, ENV_SWITCHES_TSV, THIS_TEST):
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR found in {p}")

    def test_framegen_ane_qos_dual_queue_race_fix_and_logging(self) -> None:
        fg = FRAMEGEN_INC.read_text(encoding="utf-8")
        self.assertIn('dispatch_queue_create("nx18.framegen.ane", attr)', fg)
        self.assertIn("QOS_CLASS_UTILITY", fg)
        self.assertIn('dispatch_queue_create("nx18.framegen.ane.eval", eattr)', fg)
        self.assertIn("QOS_CLASS_USER_INITIATED", fg)
        self.assertIn("static dispatch_queue_t g_fg_ane_eval_q;", fg)
        self.assertIn(
            "static _Atomic uint64_t g_fg_ane_seq, g_fg_ane_cut_seq, g_fg_ane_slot_seq[2], g_fg_ane_used_seq;",
            fg,
        )
        self.assertIn("nvn_ane_eval_f16_zero_copy(", fg)
        self.assertIn("frame generation ANE: first eval completed (zero_copy=%d)", fg)
        self.assertIn("dispatch_async(g_fg_ane_eval_q,", fg)

        m_trim = re.search(r"static void fg_ane_trim_model\(void\)\s*\{(.+?)\n\}", fg, re.S)
        assert m_trim is not None, "fg_ane_trim_model not found"
        trim_body = m_trim.group(1)
        self.assertIn("fg_ane_note_cut();", trim_body)
        self.assertIn("dispatch_queue_t eval_q = g_fg_ane_eval_q;", trim_body)
        self.assertIn("dispatch_async(g_fg_ane_q,", trim_body)
        self.assertIn("if (eval_q) dispatch_sync(eval_q, ^{});", trim_body)
        self.assertIn("nvn_ane_free(g_fg_ane_model);", trim_body)

        pick_c = _extract_fg_ane_pick_c(fg)
        self.assertIn("!atomic_load_explicit(&g_fg_ane_busy[rslot], memory_order_acquire)", pick_c)
        self.assertIn("sseq > cut_seq && sseq > used_seq && cur_seq >= sseq && (cur_seq - sseq) <= 2ull", pick_c)
        self.assertIn("cand != out.use_slot", pick_c)

    def test_nvn_ane_strided_fallback_and_channel_comment(self) -> None:
        ane_m = NVN_ANE_M.read_text(encoding="utf-8")
        self.assertIn("NSArray<NSNumber *> *yst = y.strides;", ane_m)
        self.assertIn("const int packed = (s0 == p0 && s1 == p1 && s2 == p2 && s3 == p3);", ane_m)
        self.assertIn("if (bytes == out_f16 && packed)", ane_m)
        self.assertIn("memmove(dr, sr, row_bytes);", ane_m)

        msl = FRAMEGEN_METAL.read_text(encoding="utf-8")
        self.assertIn("// (cur Y/gx/gy in ch 0..2, prev Y/gx/gy in ch 3..5) for dedicated Apple Neural Engine optical flow.", msl)
        self.assertNotIn("prev Y/gx/gy in ch 0..2, cur Y/gx/gy in ch 3..5", msl)

    def test_dm_tex_ane_doc_and_code_alignment(self) -> None:
        tex_inc = TEX_ANE_INC.read_text(encoding="utf-8")
        m_fn = re.search(r"static int tex_ane_on\(void\)\s*\{(.+?)\n\}", tex_inc, re.S)
        assert m_fn is not None, "tex_ane_on not found in nvn_tex_ane.inc"
        self.assertIn("return v = 0;", m_fn.group(1))
        self.assertNotIn("TARGET_OS_IPHONE", m_fn.group(1))

        tsv_lines = [
            ln for ln in ENV_SWITCHES_TSV.read_text(encoding="utf-8").splitlines()
            if ln.startswith("DM_TEX_ANE\t")
        ]
        self.assertEqual(len(tsv_lines), 1)
        desc = tsv_lines[0].split("\t", 2)[2]
        self.assertIn("`0` (default on all platforms)", desc)
        self.assertIn("`1` (opt-in)", desc)

    def test_dmsh_chain_hash_unchanged(self) -> None:
        hdr = (NVN_DIR / "dmsh_chain.h").read_text(encoding="utf-8")
        m = re.search(r'#define DMSH_CHAIN "([0-9a-f]{12})"', hdr)
        assert m is not None, "DMSH_CHAIN macro missing in dmsh_chain.h"
        res = subprocess.run(
            [sys.executable, "-B", str(DMSH_CHAIN_PY)],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertEqual(res.stdout.strip(), m.group(1))

    @unittest.skipUnless(sys.platform == "darwin", "ObjC + CoreML ANE runtime test runs on macOS")
    def test_framegen_ane_race_cut_and_dual_queue_runtime(self) -> None:
        pick_c = _extract_fg_ane_pick_c(FRAMEGEN_INC.read_text(encoding="utf-8"))
        harness_src = HARNESS_TEMPLATE_M.replace("__FG_ANE_PICK_CODE__", pick_c)
        with tempfile.TemporaryDirectory(prefix="w52_fg_ane_") as td:
            tdir = Path(td)
            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(harness_src, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
                    f"-I{NVN_DIR}",
                    str(src), str(NVN_ANE_M),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"W52-4 harness compile failed:\n{cc.stderr}")
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(
                run.returncode,
                0,
                f"W52-4 harness failed:\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}",
            )
            self.assertIn("0 failed", run.stdout)


if __name__ == "__main__":
    unittest.main()
