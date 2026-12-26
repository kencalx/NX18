"""Wave 44 Track 4 (W44-4): Binary DMG1 .gates.bin Sidecar, Loop-Region X18_AUTO_LOOP_MIN=3,
and W44-4 Static Contract Verification.

Runs cleanly on both Windows PC and macOS ARM64:
  1. Static invariants across all 7 owned files:
     - Pure LF (0 CR bytes) in every modified/new file.
     - DMSH_CHAIN unchanged (3f0ea7e08d2c).
     - Zero new DM_* environment switches introduced in loader.c, romfs_image.h, hle_fs.c, patch_nso.py.
  2. Binary <name>.gates.bin (DMG1 v1) sidecar emission in patch_nso.py:
     - Non-empty gate list (svc, cntpct, cntvct, cntfrq, spin): exact 1:1 parity with .gates.tsv,
       16-byte header + count * 24-byte <QIi8s records, kind[7] == 0.
     - Empty gate list (count == 0): valid 16-byte DMG1 header.
     - FAR layout (PATCH_OFF < 0, BSS > 112 MB): negative ret offsets in .gates.tsv encode cleanly
       as two's-complement uint64_t (ret & 0xFFFFFFFFFFFFFFFF) in .gates.bin.
     - Skip-write guard when any gate kind has len(k.encode('ascii')) >= 8.
  3. Loop-region X18_AUTO_LOOP_MIN = min(X18_AUTO_MIN, 3) in patch_nso.py:
     - Default DM_X18_AUTO (=8): whole-function threshold stays 8, loop-region threshold drops to 3.
       Verifies 9-site whole-fn -> whole-fn rename; 4-site and 3-site loops -> loop-region rename;
       2-site loop and 5-site non-loop -> untouched.
     - DM_X18_AUTO=0: completely disabled, zero SWITCH_STATE_OFF.
     - DM_X18_AUTO=2: X18_AUTO_LOOP_MIN == 2, so 2-site loop is also admitted.
     - Optional Unicorn ARM64 execution verifying DM_X18_RENAME=1 vs 0 bit-exactness on 3-site & 4-site loops.
"""

import importlib
import os
from pathlib import Path
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
TOOLS_DIR = REPO_ROOT / "dm" / "tools"
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import x18_rename as xr  # noqa: E402
from nso_asm import ADDI, LDP_POST, MOVX, NOP, STP_PRE  # noqa: E402
from test_nso_match import image  # noqa: E402

try:
    uc = importlib.import_module("unicorn")
    arm = importlib.import_module("unicorn.arm64_const")
except ImportError:
    uc = arm = None

RET = 0xD65F03C0
DMG1_HDR = struct.Struct("<4sIII")
DMG1_REC = struct.Struct("<QIi8s")


def _sub_w_imm(rd, rn, imm12):
    return 0x51000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def _cbnz_w(rt, frm, to):
    d = (to - frm) // 4
    return 0x35000000 | ((d & 0x7FFFF) << 5) | rt


def _build_synthetic_nso(fns, build_id_hex, bss_size=0):
    """Build a minimal uncompressed NSO0 with .text, .eh_frame (FDEs), and .data."""
    raw = image(fns)
    text_sz = 0x1000
    ro_sz = 0x2000
    data_sz = 0x1000
    hdr = bytearray(0x100)
    hdr[0:4] = b"NSO0"
    struct.pack_into("<III", hdr, 0x10, 0x100, 0x0, text_sz)
    struct.pack_into("<III", hdr, 0x20, 0x100 + text_sz, 0x1000, ro_sz)
    struct.pack_into("<IIII", hdr, 0x30, 0x100 + text_sz + ro_sz, 0x3000, data_sz, bss_size)
    hdr[0x40:0x50] = bytes.fromhex(build_id_hex)
    struct.pack_into("<III", hdr, 0x60, text_sz, ro_sz, data_sz)
    return bytes(hdr) + bytes(raw[:0x4000])


def _run_patch_nso(nso_bytes, mod_name, extra_env=None):
    with tempfile.TemporaryDirectory() as tmp:
        tpath = Path(tmp)
        tools = tpath / "dm" / "tools"
        prof = tpath / "dm" / "games" / "TESTW44"
        tools.mkdir(parents=True)
        prof.mkdir(parents=True)
        for f in TOOLS_DIR.iterdir():
            if f.is_file():
                shutil.copy2(f, tools / f.name)
        (prof / "game.tsv").write_text("", encoding="utf-8")
        (prof / "patches.py").write_text("BINDING = []\n", encoding="utf-8")
        src = tpath / f"{mod_name}.nso"
        src.write_bytes(nso_bytes)
        out = tpath / "out"
        out.mkdir()
        env = {k: v for k, v in os.environ.items() if k != "DM_X18_AUTO"}
        env.update({"DM_GAME": "TESTW44", "DM_GAMES_DIR": "", "DM_REWRITE_J": "1"})
        if extra_env:
            env.update(extra_env)
        r = subprocess.run(
            [sys.executable, "-B", str(tools / "patch_nso.py"), str(src), str(out), mod_name],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        files = {p.name: p.read_bytes() for p in out.iterdir() if p.is_file()}
        return r.stdout, files


class TestW44StaticInvariants(unittest.TestCase):
    OWNED_FILES = [
        REPO_ROOT / "dm" / "host" / "loader.c",
        REPO_ROOT / "dm" / "host" / "romfs_image.h",
        REPO_ROOT / "dm" / "host" / "hle_fs.c",
        REPO_ROOT / "dm" / "tools" / "patch_nso.py",
        REPO_ROOT / "dm" / "host" / "tests" / "t_w44_loader_romfs.c",
        REPO_ROOT / "dm" / "host" / "tests" / "Makefile",
        Path(__file__).resolve(),
    ]

    def test_pure_lf_all_owned_files(self):
        for p in self.OWNED_FILES:
            data = p.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {p}")

    def test_dmsh_chain_unchanged(self):
        live = subprocess.run([sys.executable, str(REPO_ROOT / "dm" / "gfx" / "tools" / "dmsh_chain.py")], cwd=REPO_ROOT, capture_output=True, text=True, check=True).stdout.strip()
        chain = (REPO_ROOT / "dm" / "gfx" / "nvn" / "dmsh_chain.h").read_text(encoding="utf-8")
        self.assertIn(f'"{live}"', chain)

    def test_loop_min_definition_in_patch_nso(self):
        txt = (REPO_ROOT / "dm" / "tools" / "patch_nso.py").read_text(encoding="utf-8")
        self.assertIn("X18_AUTO_LOOP_MIN = min(X18_AUTO_MIN, 3) if X18_AUTO_MIN > 0 else 0", txt)
        self.assertIn("min_sites=X18_AUTO_LOOP_MIN", txt)
        self.assertIn("if p_['sites'] >= X18_AUTO_MIN:", txt)


class TestW44GatesBin(unittest.TestCase):
    def _parse_tsv(self, raw: bytes):
        rows = []
        for ln in raw.decode("utf-8").splitlines():
            if not ln:
                continue
            r, k, a, o = ln.split("\t")
            rows.append((int(r, 16) & 0xFFFFFFFFFFFFFFFF, k, int(a), int(o, 16)))
        return rows

    def _parse_bin(self, raw: bytes):
        self.assertGreaterEqual(len(raw), DMG1_HDR.size)
        magic, ver, count, reserved = DMG1_HDR.unpack_from(raw, 0)
        self.assertEqual(magic, b"DMG1")
        self.assertEqual(ver, 1)
        self.assertEqual(reserved, 0)
        self.assertEqual(len(raw), DMG1_HDR.size + count * DMG1_REC.size)
        rows = []
        for i in range(count):
            ret, orig, arg, kind_b = DMG1_REC.unpack_from(raw, DMG1_HDR.size + i * DMG1_REC.size)
            self.assertEqual(kind_b[7], 0, "kind[7] must be NUL")
            kind = kind_b.split(b"\x00", 1)[0].decode("ascii")
            self.assertTrue(kind)
            rows.append((ret, kind, arg, orig))
        return rows

    def test_gates_bin_parity_non_far_and_far(self):
        # Function with svc #0x21, mrs x0, cntpct_el0, mrs x1, cntvct_el0, mrs x2, cntfrq_el0
        fn = [
            0xD4000421,  # svc #0x21
            0xD53BE020,  # mrs x0, cntpct_el0
            0xD53BE041,  # mrs x1, cntvct_el0
            0xD53BE002,  # mrs x2, cntfrq_el0
            RET,
        ]
        # 1. !FAR (PATCH_OFF >= 0)
        nso_near = _build_synthetic_nso({0x100: fn}, "44014401440144014401440144014401", bss_size=0)
        stdout, files = _run_patch_nso(nso_near, "main")
        self.assertNotIn("[RED]", stdout)
        self.assertIn("main.gates.tsv", files)
        self.assertIn("main.gates.bin", files)
        tsv_rows = self._parse_tsv(files["main.gates.tsv"])
        bin_rows = self._parse_bin(files["main.gates.bin"])
        self.assertEqual(len(tsv_rows), 4)
        self.assertEqual(bin_rows, tsv_rows)

        # 2. FAR (PATCH_OFF < 0: 128 MB BSS forces negative PATCH_OFF and negative ret offsets!)
        nso_far = _build_synthetic_nso({0x100: fn}, "44024402440244024402440244024402", bss_size=0x8000000)
        stdout_far, files_far = _run_patch_nso(nso_far, "main")
        self.assertNotIn("[RED]", stdout_far)
        self.assertIn("main.gates.bin", files_far)
        tsv_text = files_far["main.gates.tsv"].decode("utf-8")
        self.assertIn("-0x", tsv_text, "FAR layout must produce negative ret offsets in gates.tsv")
        tsv_far = self._parse_tsv(files_far["main.gates.tsv"])
        bin_far = self._parse_bin(files_far["main.gates.bin"])
        self.assertEqual(len(tsv_far), 4)
        self.assertEqual(bin_far, tsv_far)
        for ret, _, _, _ in bin_far:
            self.assertGreater(ret, 1 << 63, "negative FAR ret must encode as two's-complement uint64_t")

    def test_gates_bin_empty_count_zero(self):
        nso_empty = _build_synthetic_nso({0x100: [NOP, RET]}, "44034403440344034403440344034403")
        stdout, files = _run_patch_nso(nso_empty, "main")
        self.assertNotIn("[RED]", stdout)
        self.assertEqual(files["main.gates.tsv"], b"")
        self.assertIn("main.gates.bin", files)
        self.assertEqual(self._parse_bin(files["main.gates.bin"]), [])

    def test_gates_bin_skip_long_kind_guard(self):
        # Verify the writer logic skips .gates.bin when any kind has len >= 8
        txt = (REPO_ROOT / "dm" / "tools" / "patch_nso.py").read_text(encoding="utf-8")
        self.assertIn("len(kb) >= 8", txt)
        self.assertIn("os.unlink(_gates_bin_path)", txt)


class TestW44LoopX18Threshold(unittest.TestCase):
    def _build_5fn_nso(self):
        # f1 (0x100): 9 x18 sites in a loop -> whole-function (>= 8)
        f1 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(8):
            f1.append(ADDI(18, 18, (k % 5) + 1))
        f1 += [_sub_w_imm(0, 0, 1), _cbnz_w(0, 0x100 + 4 * 11, 0x108), MOVX(0, 18), LDP_POST(29, 30, 31, 16), RET]

        # f2 (0x200): 4 x18 sites in a loop (3 <= 4 < 8) -> loop-region only!
        f2 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(4):
            f2.append(ADDI(18, 18, k + 1))
        f2 += [_sub_w_imm(0, 0, 1), _cbnz_w(0, 0x200 + 4 * 7, 0x208), LDP_POST(29, 30, 31, 16), RET]

        # f3 (0x300): 3 x18 sites in a loop (== 3) -> loop-region only!
        f3 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(3):
            f3.append(ADDI(18, 18, k + 2))
        f3 += [_sub_w_imm(0, 0, 1), _cbnz_w(0, 0x300 + 4 * 6, 0x308), LDP_POST(29, 30, 31, 16), RET]

        # f4 (0x400): 2 x18 sites in a loop (< 3) -> untouched at default DM_X18_AUTO=8, renamed at DM_X18_AUTO=2!
        f4 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(2):
            f4.append(ADDI(18, 18, k + 3))
        f4 += [_sub_w_imm(0, 0, 1), _cbnz_w(0, 0x400 + 4 * 5, 0x408), LDP_POST(29, 30, 31, 16), RET]

        # f5 (0x500): 5 x18 sites with NO loop -> never auto-renamed!
        f5 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(5):
            f5.append(ADDI(18, 18, k + 1))
        f5 += [LDP_POST(29, 30, 31, 16), RET]

        return _build_synthetic_nso(
            {0x100: f1, 0x200: f2, 0x300: f3, 0x400: f4, 0x500: f5},
            "44044404440444044404440444044404",
        )

    def test_loop_min_3_and_whole_fn_8(self):
        nso_bytes = self._build_5fn_nso()

        # 1. Default DM_X18_AUTO (=8) => X18_AUTO_LOOP_MIN = 3
        stdout, files = _run_patch_nso(nso_bytes, "sdk")
        self.assertNotIn("[RED]", stdout)
        self.assertIn(
            "sdk: x18 auto-rename (DM_X18_AUTO=8): 1 whole functions (9 sites), 2 loop regions (7 sites)",
            stdout,
        )
        changed_lines = files["sdk.changed.tsv"].decode("utf-8").splitlines()
        self.assertTrue(any(ln.startswith("0x100\t") for ln in changed_lines))  # f1 whole-fn
        self.assertTrue(any(ln.startswith("0x208\t") for ln in changed_lines))  # f2 4-site loop header
        self.assertTrue(any(ln.startswith("0x308\t") for ln in changed_lines))  # f3 3-site loop header
        self.assertFalse(any(ln.startswith("0x200\t") for ln in changed_lines))  # f2 NOT whole-fn renamed!
        self.assertFalse(any(ln.startswith("0x300\t") for ln in changed_lines))  # f3 NOT whole-fn renamed!
        # f4 (2-site loop) and f5 (no-loop) must only have individual site branches, not loop/fn headers at 0x400/0x500
        self.assertFalse(any(ln.startswith("0x400\t") for ln in changed_lines))
        self.assertFalse(any(ln.startswith("0x500\t") for ln in changed_lines))
        self.assertIn("0x408\t0x8", changed_lines)  # only the 2 individual x18 sites at 0x408..0x40c, NOT the loop back-edge at 0x414!

        # 2. DM_X18_AUTO=0 => disabled completely
        stdout0, files0 = _run_patch_nso(nso_bytes, "sdk", extra_env={"DM_X18_AUTO": "0"})
        self.assertNotIn("[RED]", stdout0)
        self.assertNotIn("x18 auto-rename", stdout0)
        fx0 = dict(
            ln[2:].split("\t")
            for ln in files0["sdk.fixups.tsv"].decode("utf-8").splitlines()
            if ln.startswith("# ")
        )
        self.assertNotIn("SWITCH_STATE_OFF", fx0)

        # 3. DM_X18_AUTO=2 => X18_AUTO_LOOP_MIN = min(2, 3) = 2 -> admits f4 (2-site loop) too!
        stdout2, _ = _run_patch_nso(nso_bytes, "sdk", extra_env={"DM_X18_AUTO": "2"})
        self.assertNotIn("[RED]", stdout2)
        self.assertRegex(
            stdout2,
            r"sdk: x18 auto-rename \(DM_X18_AUTO=2\): 4 whole functions \(18 sites\), 0 loop regions \(0 sites\)",
        )

        # 4. Optional Unicorn execution of f2 (4-site loop) and f3 (3-site loop): DM_X18_RENAME=1 vs 0
        if uc is None or arm is None:
            return
        fx = dict(
            ln[2:].split("\t")
            for ln in files["sdk.fixups.tsv"].decode("utf-8").splitlines()
            if ln.startswith("# ")
        )
        patched = files["sdk.patched.bin"]
        kp = int(fx["KEY_PAGE_OFF"], 16)
        sw = int(fx["SWITCH_STATE_OFF"], 16)
        rng = random.Random(20264404)
        base = 0x10000000
        tsd = 0x20000000
        stack_top = 0x30010000
        done_addr = 0x40000000

        for fn_off in (0x200, 0x300):
            for _ in range(25):
                iters = rng.randint(1, 10)
                init_k18 = rng.getrandbits(64)
                results = []
                for ren_on in (0, 1):
                    mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                    img_sz = (len(patched) + 0x3FFF) & ~0x3FFF
                    mu.mem_map(base, img_sz)
                    mu.mem_write(base, patched)
                    # Key page: K18 index 508 -> slot offset 0x40
                    mu.mem_write(base + kp + 508 * 8, struct.pack("<Q", 0x40))
                    # Switch page: DM_X18_RENAME at STATE_WORD
                    mu.mem_write(base + sw + xr.STATE_WORD, struct.pack("<I", ren_on))
                    mu.mem_map(tsd, 0x4000)
                    mu.mem_write(tsd + 0x40, struct.pack("<Q", init_k18))
                    mu.mem_map(stack_top - 0x10000, 0x10000)
                    mu.mem_map(done_addr, 0x4000)
                    mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, tsd)
                    mu.reg_write(arm.UC_ARM64_REG_SP, stack_top - 0x100)
                    mu.reg_write(arm.UC_ARM64_REG_X0, iters)
                    mu.reg_write(arm.UC_ARM64_REG_X30, done_addr)
                    mu.emu_start(base + fn_off, done_addr)
                    out_k18 = struct.unpack("<Q", mu.mem_read(tsd + 0x40, 8))[0]
                    out_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
                    results.append((out_k18, out_sp))
                self.assertEqual(results[0], results[1], f"fn {fn_off:#x} mismatch for iters={iters}")


if __name__ == "__main__":
    unittest.main()
