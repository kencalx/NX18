"""Wave 55 Track 2 (W55-2) unit, differential, and concurrency tests:
- Zero-copy mapped .dmromfs index (romfs_image.h / hle_fs.c) on PROT_READ pages
- Tier-2 Zstd TLS trim generation & 64-read shrink (dm_zstd.h / hle_fs.c)
- Production Bug #4 tombstone duplicate-key fix & lock-free seqlock objmap_get (hle_os.c)
- RT audio underrun governor telemetry, PI locks, per-renderer render_mu, NEON voice mix (hle_audio/audren/audren_sv.c)
- O(1) handle stack, O(1) handoff peer hints, lock-free SVC 0x1A/0x34 pre-checks (hle_thread.c)
- 64-bit word-wise SVC bitmap & lock-free NSO QueryMemory fast path (hle_svc.c)
- NEON vld4q_u8/vst4q_u8 movie BGRA<->RGBA swizzle & scratch release (hle_movie.c)
- O(log2 N) bisect_left range checks & expanded insn_readonly_x18 encodings (patch_nso.py)
"""
import ast
import bisect
import os
import platform
import random
import re
import struct
import subprocess
import tempfile
from typing import Any
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
HOST_DIR = os.path.join(ROOT, "dm", "host")
TOOLS_DIR = os.path.join(ROOT, "dm", "tools")
ZSTD_DIR = os.path.join(ROOT, "dm", "third_party", "zstd")

IS_DARWIN_ARM64 = platform.system() == "Darwin" and platform.machine() == "arm64"

OWNED_FILES = [
    "dm/host/romfs_image.h",
    "dm/host/dm_zstd.h",
    "dm/host/hle_fs.c",
    "dm/host/hle_os.c",
    "dm/host/hle_audio.c",
    "dm/host/hle_audren.c",
    "dm/host/hle_audren_sv.c",
    "dm/host/hle_thread.c",
    "dm/host/hle_svc.c",
    "dm/host/hle_movie.c",
    "dm/tools/patch_nso.py",
    "dm/tools/tests/test_w55_host_romfs_audio_thread_and_svc.py",
]


def _read_text(rel_path):
    with open(os.path.join(ROOT, rel_path), "r", encoding="utf-8") as fh:
        return fh.read()


def _load_patch_nso_funcs(*names: str) -> dict[str, Any]:
    src = _read_text("dm/tools/patch_nso.py")
    tree = ast.parse(src, filename="patch_nso.py")
    ns: dict[str, Any] = {"bisect": bisect}
    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name in names:
            mod = ast.Module(body=[node], type_ignores=[])
            exec(compile(mod, "patch_nso.py", "exec"), ns)  # noqa: S102
    return ns


def _compile_and_run_c(code, extra_flags=None):
    with tempfile.TemporaryDirectory(prefix="w55_t2_") as td:
        src_path = os.path.join(td, "test.c")
        bin_path = os.path.join(td, "test_bin")
        with open(src_path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(code)
        cmd = [
            "clang",
            "-std=gnu11",
            "-O2",
            "-Wall",
            "-Wextra",
            "-Werror=implicit-function-declaration",
            "-Werror=int-conversion",
            "-Werror=incompatible-function-pointer-types",
            f"-I{HOST_DIR}",
            src_path,
            "-o",
            bin_path,
            "-lpthread",
        ]
        if extra_flags:
            cmd.extend(extra_flags)
        res = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if res.returncode != 0:
            raise AssertionError(
                f"clang failed ({res.returncode}):\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
            )
        run = subprocess.run([bin_path], capture_output=True, text=True, check=False)
        if run.returncode != 0:
            raise AssertionError(
                f"test binary failed ({run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}"
            )
        return run.stdout


class TestW55StaticAndHygiene(unittest.TestCase):
    def test_pure_lf_all_owned_files(self):
        for rel in OWNED_FILES:
            with open(os.path.join(ROOT, rel), "rb") as fh:
                raw = fh.read()
            self.assertNotIn(b"\r", raw, f"CR byte found in {rel}")

    def test_romfs_zero_copy_source_invariants(self):
        hdr = _read_text("dm/host/romfs_image.h")
        self.assertIn("uint8_t e_mapped;", hdr)
        self.assertIn("ROMFS_IDX_MMAP_MIN", hdr)
        self.assertIn("if (!m->e_mapped) free(m->e);", hdr)
        self.assertIn("romfs_entry_flags_load(", hdr)
        self.assertIn("romfs_entry_flags_fetch_or(", hdr)
        self.assertIn("romfs_head_memo_get(", hdr)
        self.assertIn("romfs_head_memo_set(", hdr)
        fs_c = _read_text("dm/host/hle_fs.c")
        self.assertIn("romfs_entry_flags_load(im,", fs_c)
        self.assertIn("romfs_entry_flags_or_fetch(im,", fs_c)
        self.assertIn("romfs_entry_flags_fetch_or(im,", fs_c)
        self.assertNotIn("__atomic_or_fetch(&ent->flags", fs_c)
        self.assertNotIn("__atomic_fetch_or(&ent->flags", fs_c)

    def test_zstd_tls_trim_and_fs_hooks(self):
        zstd_h = _read_text("dm/host/dm_zstd.h")
        self.assertIn("dm_zstd_trim_line_", zstd_h)
        self.assertIn("dm_zstd_bump_trim_gen", zstd_h)
        self.assertIn("dm_zstd_tls_trim_self", zstd_h)
        self.assertIn("DM_ZSTD_SHRINK_THRESH", zstd_h)
        self.assertIn("DM_ZSTD_SHRINK_STREAK", zstd_h)
        fs_c = _read_text("dm/host/hle_fs.c")
        self.assertIn("dm_zstd_bump_trim_gen();", fs_c)
        self.assertIn("dm_copy_big(buf, mp, sz,", fs_c)
        self.assertIn("g_nacp_cache", fs_c)
        self.assertIn("g_nacp_mu_line_", fs_c)

    def test_objmap_tombstone_and_seqlock_source(self):
        os_c = _read_text("dm/host/hle_os.c")
        self.assertIn("first_tomb", os_c)
        self.assertIn("PTHREAD_PRIO_INHERIT", os_c)
        self.assertIn("g_om_mu_line_", os_c)
        self.assertIn("g_om_seq_line_", os_c)
        self.assertIn("atomic_thread_fence(memory_order_acquire)", os_c)
        self.assertIn("atomic_thread_fence(memory_order_release)", os_c)

    def test_audio_audren_and_sv_source(self):
        au_c = _read_text("dm/host/hle_audio.c")
        self.assertIn('#include "dm_gov.h"', au_c)
        self.assertIn("dm_gov_note_audio_underrun();", au_c)
        self.assertIn("PTHREAD_PRIO_INHERIT", au_c)
        self.assertIn("g_ao_cache", au_c)
        self.assertIn("g_ao_cache_seq_line_", au_c)

        ar_c = _read_text("dm/host/hle_audren.c")
        self.assertIn("pthread_mutex_t render_mu;", ar_c)
        self.assertIn("PTHREAD_PRIO_INHERIT", ar_c)
        self.assertIn("pthread_mutex_lock(&a->render_mu);", ar_c)
        self.assertNotIn("static pthread_mutex_t g_render_mu", ar_c)

        sv_c = _read_text("dm/host/hle_audren_sv.c")
        self.assertIn("PTHREAD_PRIO_INHERIT", sv_c)
        self.assertIn("vfmaq_n_f32", sv_c)
        self.assertIn("sv_voice_mix_add", sv_c)

    def test_thread_svc_and_movie_source(self):
        th_c = _read_text("dm/host/hle_thread.c")
        self.assertIn("PTHREAD_PRIO_INHERIT", th_c)
        self.assertIn("g_hfree_stk", th_c)
        self.assertIn("h_free_slot(", th_c)
        self.assertIn("hpeers_add(", th_c)
        self.assertIn("if (ld32(addr) != (owner | WAITERS_BIT))", th_c)
        self.assertIn("int pre_ok = type == 3 ?", th_c)

        svc_c = _read_text("dm/host/hle_svc.c")
        self.assertIn("svc_bitmap_mark(", svc_c)
        self.assertIn("svc_bitmap_test_any(", svc_c)
        self.assertIn("svc_bitmap_find_free(", svc_c)
        self.assertIn("__builtin_ctzll(free_bits)", svc_c)
        self.assertIn("if (mm && !mm->nro && a >= mm->base)", svc_c)

        mv_c = _read_text("dm/host/hle_movie.c")
        self.assertIn("md_swizzle_rb_u8(", mv_c)
        self.assertIn("vld4q_u8", mv_c)
        self.assertIn("vst4q_u8", mv_c)
        self.assertIn("free(d->hold);", mv_c)

    def test_line128_zero_offenders_on_owned_c_files(self):
        line128_py = os.path.join(HOST_DIR, "tests", "line128.py")
        if not os.path.isfile(line128_py):
            self.skipTest("line128.py not present")
        ns: dict[str, Any] = {"__file__": line128_py}
        with open(line128_py, "r", encoding="utf-8") as fh:
            exec(compile(fh.read(), line128_py, "exec"), ns)  # noqa: S102
        declared_fn = ns.get("declared")
        shared_fn = ns.get("declared_shared")
        if declared_fn is None or shared_fn is None:
            self.skipTest("line128.py missing declared/declared_shared")
        c_files = [os.path.join(ROOT, rel) for rel in OWNED_FILES if rel.endswith((".c", ".h"))]
        dm_lines = declared_fn(c_files)
        shared = shared_fn(c_files, dm_lines)
        # None of our new W55 globals may appear as unpadded top-level _Atomic / mutex / unfair_lock globals
        w55_syms = {
            "g_nacp_mu_line_",
            "g_om_mu_line_",
            "g_om_seq_line_",
            "g_ao_cache_seq_line_",
            "g_ar_once_line_",
            "dm_zstd_trim_line_",
            "g_om_lock",
            "g_render_mu",
        }
        for sym in w55_syms:
            self.assertNotIn(sym, shared, f"W55 symbol {sym} flagged as unpadded shared global: {shared.get(sym)}")
        # Headers dm_zstd.h and romfs_image.h must have zero unpadded shared globals
        for rel in ("dm/host/dm_zstd.h", "dm/host/romfs_image.h"):
            hdr_shared = shared_fn([os.path.join(ROOT, rel)], declared_fn([os.path.join(ROOT, rel)]))
            self.assertEqual(hdr_shared, {}, f"unpadded shared globals in {rel}: {hdr_shared}")


class TestW55PatchNsoRewriter(unittest.TestCase):
    def setUp(self):
        self.ns = _load_patch_nso_funcs("insn_readonly_x18", "_sorted_range_has")
        self.insn_ro = self.ns["insn_readonly_x18"]
        self.range_has = self.ns["_sorted_range_has"]

    def test_insn_readonly_x18_loads_and_stores(self):
        # Unsigned-offset loads from [x18, #uimm] with Rt != 18
        ldrb_uimm = 0x39400000 | (7 << 10) | (18 << 5) | 0        # ldrb w0, [x18, #7]
        ldrh_uimm = 0x79400000 | (7 << 10) | (18 << 5) | 1        # ldrh w1, [x18, #14]
        ldrsw_uimm = 0xB9800000 | (3 << 10) | (18 << 5) | 2       # ldrsw x2, [x18, #12]
        ldur_x = 0xF8400000 | ((0x1F8) << 12) | (18 << 5) | 3     # ldur x3, [x18, #-8]
        ldurb_w = 0x38400000 | (5 << 12) | (18 << 5) | 4          # ldurb w4, [x18, #5]
        ldurh_w = 0x78400000 | (6 << 12) | (18 << 5) | 5          # ldurh w5, [x18, #6]
        ldursw_x = 0xB8800000 | (4 << 12) | (18 << 5) | 6         # ldursw x6, [x18, #4]

        # Register-offset loads/stores (bits [21]=1, [11:10]=10, option in {2,3,6,7})
        ldr_reg = 0xF8600800 | (1 << 16) | (3 << 13) | (1 << 12) | (18 << 5) | 0   # ldr x0, [x18, x1, lsl #3]
        ldrb_reg = 0x38600800 | (1 << 16) | (3 << 13) | (18 << 5) | 0              # ldrb w0, [x18, x1]
        ldrh_reg = 0x78600800 | (2 << 16) | (3 << 13) | (1 << 12) | (18 << 5) | 0  # ldrh w0, [x18, x2, lsl #1]
        ldrsw_reg = 0xB8A00800 | (3 << 16) | (2 << 13) | (1 << 12) | (18 << 5) | 0 # ldrsw x0, [x18, w3, uxtw #2]
        str_reg = 0xF8200800 | (18 << 16) | (3 << 13) | (1 << 12) | (0 << 5) | 1   # str x1, [x0, x18, lsl #3]
        str_reg_rt18 = 0xF8200800 | (1 << 16) | (3 << 13) | (0 << 5) | 18          # str x18, [x0, x1]
        ldr_fp_reg = 0xFC600800 | (1 << 16) | (3 << 13) | (18 << 5) | 0            # ldr d0, [x18, x1]

        # Shifted-register ADD/SUB/CMP/TST/ORR
        cmp_reg = 0xEB000000 | (1 << 16) | (18 << 5) | 31         # cmp x18, x1
        tst_reg = 0xEA000000 | (1 << 16) | (18 << 5) | 31         # tst x18, x1
        add_reg = 0x8B000000 | (1 << 16) | (2 << 10) | (18 << 5) | 0  # add x0, x18, x1, lsl #2
        orr_reg = 0xAA000000 | (18 << 16) | (2 << 5) | 0          # orr x0, x2, x18

        for name, word in [
            ("ldrb_uimm", ldrb_uimm),
            ("ldrh_uimm", ldrh_uimm),
            ("ldrsw_uimm", ldrsw_uimm),
            ("ldur_x", ldur_x),
            ("ldurb_w", ldurb_w),
            ("ldurh_w", ldurh_w),
            ("ldursw_x", ldursw_x),
            ("ldr_reg", ldr_reg),
            ("ldrb_reg", ldrb_reg),
            ("ldrh_reg", ldrh_reg),
            ("ldrsw_reg", ldrsw_reg),
            ("str_reg", str_reg),
            ("str_reg_rt18", str_reg_rt18),
            ("ldr_fp_reg", ldr_fp_reg),
            ("cmp_reg", cmp_reg),
            ("tst_reg", tst_reg),
            ("add_reg", add_reg),
            ("orr_reg", orr_reg),
        ]:
            self.assertTrue(self.insn_ro(word), f"expected readonly True for {name} ({word:#010x})")

    def test_insn_readonly_x18_rejects_writes_and_writeback(self):
        # Any load or ALU with Rt/Rd == 18 MUST be rejected
        ldr_rt18 = 0xF9400000 | (1 << 10) | (18 << 5) | 18        # ldr x18, [x18, #8]
        ldrb_rt18 = 0x39400000 | (1 << 10) | (18 << 5) | 18       # ldrb w18, [x18, #1]
        ldrh_rt18 = 0x79400000 | (1 << 10) | (18 << 5) | 18       # ldrh w18, [x18, #2]
        ldrsw_rt18 = 0xB9800000 | (1 << 10) | (18 << 5) | 18      # ldrsw x18, [x18, #4]
        ldur_rt18 = 0xF8400000 | (8 << 12) | (18 << 5) | 18       # ldur x18, [x18, #8]
        ldr_reg_rt18 = 0xF8600800 | (1 << 16) | (3 << 13) | (18 << 5) | 18  # ldr x18, [x18, x1]
        add_rd18 = 0x8B000000 | (1 << 16) | (18 << 5) | 18        # add x18, x18, x1
        orr_rd18 = 0xAA000000 | (1 << 16) | (18 << 5) | 18        # orr x18, x18, x1

        # Pre-index and post-index writeback on x18 MUST be rejected
        ldr_pre = 0xF8400C00 | (8 << 12) | (18 << 5) | 0          # ldr x0, [x18, #8]!
        ldr_post = 0xF8400400 | (8 << 12) | (18 << 5) | 0         # ldr x0, [x18], #8
        str_pre = 0xF8000C00 | (8 << 12) | (18 << 5) | 0          # str x0, [x18, #8]!
        str_post = 0xF8000400 | (8 << 12) | (18 << 5) | 0         # str x0, [x18], #8
        ldp_pre = 0xA9C00000 | (2 << 15) | (1 << 10) | (18 << 5) | 0   # ldp x0, x1, [x18, #16]!
        ldp_post = 0xA8C00000 | (2 << 15) | (1 << 10) | (18 << 5) | 0  # ldp x0, x1, [x18], #16

        # Unallocated encodings MUST be rejected
        ldr_reg_bad_opt = 0xF8600800 | (1 << 16) | (0 << 13) | (18 << 5) | 0
        add_bad_shift = 0x8B000000 | (3 << 22) | (1 << 16) | (18 << 5) | 0
        add32_bad_imm6 = 0x0B000000 | (1 << 16) | (32 << 10) | (18 << 5) | 0

        for name, word in [
            ("ldr_rt18", ldr_rt18),
            ("ldrb_rt18", ldrb_rt18),
            ("ldrh_rt18", ldrh_rt18),
            ("ldrsw_rt18", ldrsw_rt18),
            ("ldur_rt18", ldur_rt18),
            ("ldr_reg_rt18", ldr_reg_rt18),
            ("add_rd18", add_rd18),
            ("orr_rd18", orr_rd18),
            ("ldr_pre", ldr_pre),
            ("ldr_post", ldr_post),
            ("str_pre", str_pre),
            ("str_post", str_post),
            ("ldp_pre", ldp_pre),
            ("ldp_post", ldp_post),
            ("ldr_reg_bad_opt", ldr_reg_bad_opt),
            ("add_bad_shift", add_bad_shift),
            ("add32_bad_imm6", add32_bad_imm6),
        ]:
            self.assertFalse(self.insn_ro(word), f"expected readonly False for {name} ({word:#010x})")

    def test_bisect_helpers_exact_equivalence_vs_linear_oracle(self):
        rng = random.Random(0x55220011)
        # 1. _sorted_range_has vs any(lo <= x < hi for x in arr)
        for _ in range(300):
            arr = sorted(rng.sample(range(0, 4096, 4), rng.randint(0, 64)))
            lo = rng.randint(0, 4096)
            hi = lo + rng.randint(0, 512)
            got = self.range_has(arr, lo, hi)
            ref = any(lo <= x < hi for x in arr)
            self.assertEqual(got, ref)

        # 2. Merged-span _in_windows equivalence
        for _ in range(200):
            raw = []
            for _ in range(rng.randint(0, 32)):
                a = rng.randint(0, 2000) * 4
                b = a + rng.randint(1, 16) * 4
                raw.append((a, b))
            spans = []
            for wlo, whi in sorted(raw):
                if spans and wlo <= spans[-1][1]:
                    if whi > spans[-1][1]:
                        spans[-1] = (spans[-1][0], whi)
                else:
                    spans.append((wlo, whi))
            starts = [lo for lo, _ in spans]
            for _ in range(32):
                off = rng.randint(0, 2050) * 4
                idx = bisect.bisect_right(starts, off) - 1
                got = idx >= 0 and off < spans[idx][1]
                ref = any(lo <= off < hi for lo, hi in raw)
                self.assertEqual(got, ref)

        # 3. _ext_jumps_overlap equivalence
        for _ in range(200):
            jumps = {}
            for _ in range(rng.randint(0, 25)):
                at = rng.randint(0, 2000) * 4
                b = rng.randint(0, 2000) * 4
                w = rng.randint(1, 64)
                jumps[at] = (b, w)
            j_spans = sorted((b_, b_ + 4 * w_, at_) for at_, (b_, w_) in jumps.items())
            j_lo = [x[0] for x in j_spans]
            j_hi_max = []
            hi_run = 0
            for _, hi_, _ in j_spans:
                if hi_ > hi_run:
                    hi_run = hi_
                j_hi_max.append(hi_run)
            for _ in range(16):
                lo_ = rng.randint(0, 2000) * 4
                hi_ = lo_ + rng.randint(1, 128) * 4
                i_ = bisect.bisect_left(j_lo, hi_) - 1
                got = False
                while i_ >= 0 and j_hi_max[i_] > lo_ + 4:
                    _, jhi_, at_ = j_spans[i_]
                    if jhi_ > lo_ + 4 and not (lo_ <= at_ < hi_):
                        got = True
                        break
                    i_ -= 1
                ref = any(
                    not (lo_ <= at_ < hi_) and b_ < hi_ and b_ + 4 * w_ > lo_ + 4
                    for at_, (b_, w_) in jumps.items()
                )
                self.assertEqual(got, ref)

        # 4. _spin_in_range equivalence
        for _ in range(200):
            spin_regions = []
            for _ in range(rng.randint(0, 20)):
                t = rng.randint(0, 2000) * 4
                r_set = {t + rng.randint(0, 30) * 4 for _ in range(rng.randint(1, 8))}
                spin_regions.append({"T": t, "R": r_set})
            pts = sorted((a, idx) for idx, g in enumerate(spin_regions) for a in g["R"])
            addrs = [p[0] for p in pts]
            for _ in range(16):
                s_ = rng.randint(0, 2000) * 4
                e_ = s_ + rng.randint(1, 128) * 4
                i0 = bisect.bisect_left(addrs, s_)
                i1 = bisect.bisect_left(addrs, e_)
                got = (
                    []
                    if i0 >= i1
                    else [spin_regions[idx]["T"] for idx in sorted({p[1] for p in pts[i0:i1]})]
                )
                ref = [g["T"] for g in spin_regions if any(s_ <= a < e_ for a in g["R"])]
                self.assertEqual(got, ref)


class TestW55AlgorithmsPortable(unittest.TestCase):
    def test_64bit_bitmap_wordwise_parity_python_oracle(self):
        rng = random.Random(0xB17DA7A)
        nbits = 512
        words = [0] * (nbits // 64)
        oracle = [0] * nbits

        def mask_n(n):
            return 0xFFFFFFFFFFFFFFFF if n == 64 else ((1 << n) - 1)

        def bm_mark(lo, hi, val):
            b = lo
            while b < hi:
                sh = b & 63
                n = min(hi - b, 64 - sh)
                m = mask_n(n) << sh
                if val:
                    words[b >> 6] |= m
                else:
                    words[b >> 6] &= ~m & 0xFFFFFFFFFFFFFFFF
                b += n

        def bm_test_any(lo, hi):
            b = lo
            while b < hi:
                sh = b & 63
                n = min(hi - b, 64 - sh)
                m = mask_n(n) << sh
                if words[b >> 6] & m:
                    return True
                b += n
            return False

        def bm_find_free(lo, hi):
            b = lo
            while b < hi:
                sh = b & 63
                n = min(hi - b, 64 - sh)
                m = mask_n(n) << sh
                fb = (~words[b >> 6] & 0xFFFFFFFFFFFFFFFF) & m
                if fb:
                    tz = (fb & -fb).bit_length() - 1
                    return (b & ~63) + tz
                b += n
            return hi

        edges = [0, 1, 2, 62, 63, 64, 65, 127, 128, 129, 255, 256, 511, 512]
        for step in range(600):
            if step < 100:
                lo = rng.choice(edges)
                hi = rng.choice(edges)
                if lo > hi:
                    lo, hi = hi, lo
            else:
                lo = rng.randint(0, nbits)
                hi = rng.randint(lo, nbits)
            val = rng.randint(0, 1)
            bm_mark(lo, hi, val)
            for i in range(lo, hi):
                oracle[i] = val

            qlo = rng.randint(0, nbits)
            qhi = rng.randint(qlo, nbits)
            self.assertEqual(bm_test_any(qlo, qhi), any(oracle[qlo:qhi]))
            ref_free = qhi
            for i in range(qlo, qhi):
                if oracle[i] == 0:
                    ref_free = i
                    break
            self.assertEqual(bm_find_free(qlo, qhi), ref_free)

    def test_bgra_rgba_swizzle_widths_python_check(self):
        rng = random.Random(0x5B1221E)
        for w in (1, 15, 16, 17, 1920):
            src = bytes(rng.getrandbits(8) for _ in range(w * 4))
            dst = bytearray(w * 4)
            for k in range(0, w * 4, 4):
                dst[k] = src[k + 2]
                dst[k + 1] = src[k + 1]
                dst[k + 2] = src[k]
                dst[k + 3] = src[k + 3]
            # Double-swizzle is identity
            back = bytearray(w * 4)
            for k in range(0, w * 4, 4):
                back[k] = dst[k + 2]
                back[k + 1] = dst[k + 1]
                back[k + 2] = dst[k]
                back[k + 3] = dst[k + 3]
            self.assertEqual(bytes(back), src)


@unittest.skipUnless(IS_DARWIN_ARM64, "Darwin ARM64 compiled C harnesses run on macOS Apple Silicon")
class TestW55DarwinRuntimeHarnesses(unittest.TestCase):
    def test_objmap_tombstone_regression_and_seqlock_mt_stress(self):
        # Extract the exact objmap section from dm/host/hle_os.c and compile it standalone
        os_c = _read_text("dm/host/hle_os.c")
        m = re.search(
            r"// ---------- Side table ----------.*?^void \*objmap_del\(const void \*k\) \{.*?^\}",
            os_c,
            re.M | re.S,
        )
        self.assertIsNotNone(m, "could not locate objmap block in hle_os.c")
        assert m is not None
        objmap_src = m.group(0)
        harness = f"""
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

{objmap_src}

static _Atomic int g_stop = 0;
static uintptr_t g_keys[64];

static void *writer_fn(void *arg) {{
    int tid = (int)(intptr_t)arg;
    for (int it = 0; it < 20000; it++) {{
        int idx = (it + tid * 17) & 63;
        const void *k = (const void *)g_keys[idx];
        void *v = (void *)(uintptr_t)(0x100000u + (unsigned)idx * 16u);
        objmap_put(k, v);
        if ((it & 3) == 0) {{
            (void)objmap_del(k);
            objmap_put(k, v);
        }}
    }}
    return NULL;
}}

static void *reader_fn(void *arg) {{
    (void)arg;
    while (!atomic_load_explicit(&g_stop, memory_order_acquire)) {{
        for (int idx = 0; idx < 64; idx++) {{
            const void *k = (const void *)g_keys[idx];
            void *expected = (void *)(uintptr_t)(0x100000u + (unsigned)idx * 16u);
            void *got = objmap_get(k);
            if (got != NULL && got != expected) {{
                fprintf(stderr, "SEQLOCK CORRUPTION idx=%d got=%p expected=%p\\n", idx, got, expected);
                abort();
            }}
        }}
    }}
    return NULL;
}}

int main(void) {{
    // 1. Find two distinct keys with identical om_h() hash bucket to trigger exact Bug #4 collision!
    const void *k1 = (const void *)(uintptr_t)0x10000000ull;
    unsigned h1 = om_h(k1);
    const void *k2 = NULL;
    for (uintptr_t cand = 0x10000008ull; cand < 0x40000000ull; cand += 8ull) {{
        if (om_h((const void *)cand) == h1) {{ k2 = (const void *)cand; break; }}
    }}
    assert(k2 != NULL);
    void *v1 = (void *)0x1111, *v2_old = (void *)0x2222, *v2_new = (void *)0x3333;
    objmap_put(k1, v1);
    objmap_put(k2, v2_old);
    assert(objmap_del(k1) == v1);
    // Re-putting k2 after k1 turned into tombstone MUST update k2 in place, NEVER create a duplicate!
    objmap_put(k2, v2_new);
    assert(objmap_get(k2) == v2_new);
    assert(objmap_del(k2) == v2_new);
    assert(objmap_get(k2) == NULL);

    // 2. Multi-threaded lock-free seqlock stress
    for (int i = 0; i < 64; i++) g_keys[i] = 0x20000000ull + (uintptr_t)i * 64ull;
    pthread_t rth[4], wth[2];
    for (int i = 0; i < 4; i++) assert(pthread_create(&rth[i], NULL, reader_fn, NULL) == 0);
    for (int i = 0; i < 2; i++) assert(pthread_create(&wth[i], NULL, writer_fn, (void *)(intptr_t)i) == 0);
    for (int i = 0; i < 2; i++) pthread_join(wth[i], NULL);
    atomic_store_explicit(&g_stop, 1, memory_order_release);
    for (int i = 0; i < 4; i++) pthread_join(rth[i], NULL);
    for (int i = 0; i < 64; i++) assert(objmap_get((const void *)g_keys[i]) == (void *)(uintptr_t)(0x100000u + (unsigned)i * 16u));
    puts("OBJMAP_OK");
    return 0;
}}
"""
        out = _compile_and_run_c(harness)
        self.assertIn("OBJMAP_OK", out)

    def test_romfs_zero_copy_prot_read_mapped_index(self):
        # Build a valid DMROMFS1 image with 750 files so index size is > 18 KiB (>= ROMFS_IDX_MMAP_MIN = 16384)
        with tempfile.TemporaryDirectory(prefix="w55_romfs_") as td:
            img_path = os.path.join(td, "big.dmromfs")
            nfiles = 750
            names_buf = bytearray()
            entries = []
            # Root dir entry 0: type=0, a=1, b=nfiles
            entries.append((1, nfiles, 0, 0, 0, 0))
            data_buf = bytearray()
            data_off = 32  # DMROMFS1 header size
            for i in range(nfiles):
                nm = f"f_{i:04d}.zs" if i == 5 else f"f_{i:04d}.bin"
                nm_b = nm.encode("ascii")
                noff = len(names_buf)
                names_buf.extend(nm_b)
                payload = b"BAD!" if i == 5 else b"OKAY"
                flags = 0x01 if i == 7 else 0  # IMG_ENT_DAMAGED on file 7
                entries.append((data_off + len(data_buf), len(payload), noff, len(nm_b), 1, flags))
                data_buf.extend(payload)
            # Pad data section so ioff is 8-byte aligned
            while (data_off + len(data_buf)) & 7:
                data_buf.append(0)
            ioff = data_off + len(data_buf)
            idx_buf = bytearray()
            for a, b, nm_off, nlen, typ, fl in entries:
                idx_buf.extend(struct.pack("<QQIHBB", a, b, nm_off, nlen, typ, fl))
            idx_buf.extend(names_buf)
            self.assertGreaterEqual(len(idx_buf), 16384)
            hdr = b"DMROMFS1" + struct.pack("<QQQ", ioff, len(idx_buf), len(entries))
            with open(img_path, "wb") as fh:
                fh.write(hdr)
                fh.write(data_buf)
                fh.write(idx_buf)

            harness = f"""
#include <assert.h>
#include <stdio.h>
#include "romfs_image.h"

int main(void) {{
    romfs_img *im = romfs_image_open("{img_path}");
    assert(im != NULL);
    assert(im->map != NULL);
    assert(im->e_mapped == 1);
    assert((const uint8_t *)im->e >= im->map && (const uint8_t *)im->e < im->map + im->map_len);

    // Mutating runtime flags and memo on PROT_READ mapped index MUST NOT SIGBUS/SIGSEGV and MUST stay disjoint!
    uint64_t k = 6; // f_0005.zs
    assert(romfs_head_memo_get(im, k) == 0);
    uint8_t fl = romfs_entry_flags_or_fetch(im, k, IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD);
    assert((fl & (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD)) == (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD));
    romfs_head_memo_set(im, k, 2);
    assert(romfs_head_memo_get(im, k) == 2);
    uint8_t prev = romfs_entry_flags_fetch_or(im, k, IMG_ENT_REPORTED);
    assert((prev & IMG_ENT_REPORTED) == 0);
    uint8_t prev2 = romfs_entry_flags_fetch_or(im, k, IMG_ENT_REPORTED);
    assert((prev2 & IMG_ENT_REPORTED) != 0);
    assert(romfs_head_memo_get(im, k) == 2);
    uint8_t full = romfs_entry_flags_load(im, k);
    assert((full & (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_REPORTED)) ==
           (IMG_ENT_HEAD_READ | IMG_ENT_BAD_HEAD | IMG_ENT_REPORTED));
    // On-disk mapped entry remained untouched
    assert(im->e[k].flags == 0);

    // Damaged entry preserves on-disk IMG_ENT_DAMAGED while setting runtime IMG_ENT_REPORTED
    uint64_t kd = 8; // f_0007.bin (IMG_ENT_DAMAGED)
    assert((romfs_entry_flags_load(im, kd) & IMG_ENT_DAMAGED) != 0);
    assert((romfs_entry_flags_fetch_or(im, kd, IMG_ENT_REPORTED) & IMG_ENT_REPORTED) == 0);
    assert((romfs_entry_flags_load(im, kd) & (IMG_ENT_DAMAGED | IMG_ENT_REPORTED)) ==
           (IMG_ENT_DAMAGED | IMG_ENT_REPORTED));

    romfs_image_close(im);
    puts("ROMFS_ZERO_COPY_OK");
    return 0;
}}
"""
            out = _compile_and_run_c(harness)
            self.assertIn("ROMFS_ZERO_COPY_OK", out)

    def test_zstd_tls_trim_generation_and_shrink(self):
        zstd_h = os.path.join(ZSTD_DIR, "zstd.h")
        if not os.path.isfile(zstd_h):
            self.skipTest("bundled zstd.h not present")
        # Compile dm_zstd.h against a lightweight stub for ZSTD_createDCtx/freeDCtx so no full zstd link needed
        harness = """
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#define DM_ZSTD 1
#include "dm_zstd.h"

ZSTD_DCtx *ZSTD_createDCtx(void) { return (ZSTD_DCtx *)calloc(1, 64); }
size_t ZSTD_freeDCtx(ZSTD_DCtx *dctx) { free(dctx); return 0; }
size_t ZSTD_decompress(void *d, size_t dc, const void *s, size_t ss) { (void)d;(void)dc;(void)s;(void)ss; return 0; }
size_t ZSTD_decompressDCtx(ZSTD_DCtx *c, void *d, size_t dc, const void *s, size_t ss) { (void)c;(void)d;(void)dc;(void)s;(void)ss; return 0; }
size_t ZSTD_decompress_usingDDict(ZSTD_DCtx *c, void *d, size_t dc, const void *s, size_t ss, const ZSTD_DDict *dd) { (void)c;(void)d;(void)dc;(void)s;(void)ss;(void)dd; return 0; }
unsigned ZSTD_isError(size_t code) { (void)code; return 0; }
size_t ZSTD_DCtx_reset(ZSTD_DCtx *c, ZSTD_ResetDirective r) { (void)c;(void)r; return 0; }
size_t ZSTD_DCtx_refDDict(ZSTD_DCtx *c, const ZSTD_DDict *d) { (void)c;(void)d; return 0; }
ZSTD_DDict *ZSTD_createDDict(const void *b, size_t s) { (void)b;(void)s; return NULL; }
size_t ZSTD_freeDDict(ZSTD_DDict *d) { (void)d; return 0; }

int main(void) {
    int owned = 0;
    uint8_t *b = dm_zstd_scratch(768u * 1024u, &owned);
    assert(b != NULL && owned == 0);
    dm_zstd_tls *t = dm_zstd_tls_get();
    assert(t != NULL && t->cbuf_cap >= 768u * 1024u);
    assert(dm_zstd_dctx() != NULL && t->dctx != NULL);

    // 1. Bumping global trim generation frees TLS buffers on next access
    dm_zstd_bump_trim_gen();
    t = dm_zstd_tls_get();
    assert(t->dctx == NULL && t->cbuf == NULL && t->cbuf_cap == 0);

    // 2. 64 consecutive small reads shrink oversized (> 512 KiB) scratch buffer
    b = dm_zstd_scratch(768u * 1024u, &owned);
    assert(b != NULL && owned == 0 && t->cbuf_cap >= 768u * 1024u);
    for (int i = 0; i < 64; i++) {
        uint8_t *s = dm_zstd_scratch(16u * 1024u, &owned);
        assert(s != NULL && owned == 0);
    }
    assert(t->cbuf_cap <= 512u * 1024u);
    dm_zstd_tls_trim_self();
    assert(t->cbuf == NULL && t->cbuf_cap == 0);
    puts("ZSTD_TRIM_OK");
    return 0;
}
"""
        out = _compile_and_run_c(harness, extra_flags=[f"-I{ZSTD_DIR}"])
        self.assertIn("ZSTD_TRIM_OK", out)

    def test_svc_64bit_bitmap_and_neon_swizzle_and_voice_mix(self):
        # Extract svc_bitmap_* from hle_svc.c, md_swizzle_rb_u8 from hle_movie.c, sv_voice_mix_add from hle_audren_sv.c
        svc_c = _read_text("dm/host/hle_svc.c")
        bm_m = re.search(
            r"static uint64_t alias_mask\(.*?^static inline uint64_t svc_bitmap_find_free\(.*?^\}",
            svc_c,
            re.M | re.S,
        )
        self.assertIsNotNone(bm_m)
        assert bm_m is not None

        mv_c = _read_text("dm/host/hle_movie.c")
        sw_m = re.search(
            r"static void md_swizzle_rb_u8\(.*?^\}",
            mv_c,
            re.M | re.S,
        )
        self.assertIsNotNone(sw_m)
        assert sw_m is not None

        sv_c = _read_text("dm/host/hle_audren_sv.c")
        vm_m = re.search(
            r"static inline void sv_voice_mix_add\(.*?^\}",
            sv_c,
            re.M | re.S,
        )
        self.assertIsNotNone(vm_m)
        assert vm_m is not None

        harness = f"""
#include <arm_neon.h>
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

{bm_m.group(0)}

{sw_m.group(0)}

{vm_m.group(0)}

static uint64_t xs64(uint64_t *s) {{
    uint64_t x = *s; x ^= x << 13; x ^= x >> 7; x ^= x << 17; *s = x; return x;
}}

int main(void) {{
    uint64_t rng = 0x5522aabbccddeeffull;

    // 1. 64-bit word-wise bitmap randomized parity across 600 edge alignments
    uint64_t bm[8] = {{0}};
    uint8_t oracle[512] = {{0}};
    const uint64_t edges[] = {{0, 1, 2, 62, 63, 64, 65, 127, 128, 129, 255, 256, 511, 512}};
    for (int step = 0; step < 600; step++) {{
        uint64_t lo, hi;
        if (step < 120) {{
            lo = edges[xs64(&rng) % 14];
            hi = edges[xs64(&rng) % 14];
            if (lo > hi) {{ uint64_t t = lo; lo = hi; hi = t; }}
        }} else {{
            lo = xs64(&rng) % 513;
            hi = lo + (xs64(&rng) % (513 - lo));
        }}
        int set = (int)(xs64(&rng) & 1);
        svc_bitmap_mark(bm, lo, hi, set);
        for (uint64_t b = lo; b < hi; b++) oracle[b] = (uint8_t)set;

        uint64_t qlo = xs64(&rng) % 513;
        uint64_t qhi = qlo + (xs64(&rng) % (513 - qlo));
        int ref_any = 0;
        uint64_t ref_free = qhi;
        for (uint64_t b = qlo; b < qhi; b++) {{
            if (oracle[b]) ref_any = 1;
            if (!oracle[b] && ref_free == qhi) ref_free = b;
        }}
        assert(svc_bitmap_test_any(bm, qlo, qhi) == ref_any);
        assert(svc_bitmap_find_free(bm, qlo, qhi) == ref_free);
    }}

    // 2. NEON BGRA<->RGBA swizzle parity across widths 1, 15, 16, 17, 1920
    const size_t widths[] = {{1, 15, 16, 17, 1920}};
    for (size_t wi = 0; wi < 5; wi++) {{
        size_t n = widths[wi] * 4;
        uint8_t *src = malloc(n), *got = malloc(n), *ref = malloc(n);
        assert(src && got && ref);
        for (size_t i = 0; i < n; i++) src[i] = (uint8_t)xs64(&rng);
        md_swizzle_rb_u8(got, src, n);
        for (size_t k = 0; k < n; k += 4) {{
            ref[k] = src[k + 2]; ref[k + 1] = src[k + 1]; ref[k + 2] = src[k]; ref[k + 3] = src[k + 3];
        }}
        assert(memcmp(got, ref, n) == 0);
        free(src); free(got); free(ref);
    }}

    // 3. NEON vfmaq_n_f32 voice mix parity across lengths 1, 3, 4, 7, 8, 15, 240, 243
    const int lens[] = {{1, 3, 4, 7, 8, 15, 240, 243}};
    for (size_t li = 0; li < 8; li++) {{
        int S = lens[li];
        float o_got[256], o_ref[256], src[256];
        for (int i = 0; i < S; i++) {{
            o_got[i] = o_ref[i] = ((float)(i - 100)) * 0.25f;
            src[i] = ((float)((i * 37) % 199 - 99)) * 0.125f;
        }}
        float g = 0.70710677f;
        sv_voice_mix_add(o_got, src, g, S);
        for (int i = 0; i < S; i++) {{
            float ref_v = fmaf(src[i], g, o_ref[i]);
            assert(fabsf(o_got[i] - ref_v) <= 1e-5f);
        }}
    }}
    puts("BITMAP_NEON_VOICE_OK");
    return 0;
}}
"""
        out = _compile_and_run_c(harness)
        self.assertIn("BITMAP_NEON_VOICE_OK", out)


if __name__ == "__main__":
    unittest.main()
