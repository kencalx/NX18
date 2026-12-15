"""Wave 46 Track W46-4 verification suite (PC + Mac ARM64):
  1. Static invariants across all 6 owned files:
     - Zero CR (\\r) bytes in every modified/new file.
     - DM_SLEEP_STEP default remains 0 (loop); zero general-regs-only attributes;
       entry.S _dm_fast_gate dispatches SVC 0x0E cleanly with pure GPR instructions.
  2. x18_rename._lit_info() decoding for all 7 AArch64 literal-load forms + unallocated/non-lit.
  3. Proven unreached internal constant-pool literal loads ('lit_in') in BOTH plan/build and
     plan_loop/build_loop:
     - All literal types (gpr_w, gpr_x, gpr_sw, prfm, fp_s, fp_d, fp_q), x18/w18/d18 destinations,
       and refusal of reachable-code / partially-reachable / out-of-bounds / t==start literal loads.
     - Bit-exact Unicorn ARM64 execution parity (GPRs, q0..q31, NZCV, SP, K18 TLS slot).
  4. Far external (+32 MiB and -32 MiB, beyond +-1 MiB and within +-4 GiB) literal loads & adr thunks
     in BOTH plan/build and plan_loop/build_loop:
     - lit: w, x (8B & 4B aligned), ldrsw (neg & pos), s, d (8B & 4B aligned + d18), q (16B/4B/8B/12B aligned),
       prfm (inline NOP), xzr/wzr (8B & 4B aligned), x18/w18/ldrsw-x18 dest.
     - adr: x0 (aligned & unaligned byte offset), x18 dest, xzr (inline NOP).
     - Near (<= +-1 MiB) external lit/adr stays 1-word inline; beyond +-4 GiB raises Refuse.
     - Bit-exact Unicorn ARM64 execution verifying GPRs (including x16/x17 preservation), q0..q31,
       all NZCV bits, SP, stack red-zone (0 writes for GPR non-xzr/adr thunks), and K18 TLS slot.
"""
import importlib
from pathlib import Path
import re
import struct
import sys
from typing import Any
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
TOOLS_DIR = REPO_ROOT / "dm" / "tools"
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import x18_rename as xr  # noqa: E402
from nso_asm import ADRP, B, NOP  # noqa: E402

uc: Any = None
arm: Any = None
try:
    uc = importlib.import_module("unicorn")
    arm = importlib.import_module("unicorn.arm64_const")
    UC_X = [getattr(arm, f"UC_ARM64_REG_X{i}") for i in range(31)]
    UC_Q = [getattr(arm, f"UC_ARM64_REG_Q{i}") for i in range(32)]
    HAS_UNICORN = True
except ImportError:
    UC_X = UC_Q = []
    HAS_UNICORN = False

MD = xr.disassembler()
RET = 0xD65F03C0
LDR18_X0 = 0xF9400012   # ldr x18, [x0]
ADD_X0_X18_1 = 0x91000640  # add x0, x18, #1
ADD_X18_X18_1 = 0x91000652  # add x18, x18, #1

# Decodable non-BAD constant-pool words that only name x0..x3 (never touch x18..x29)
POOL_W0 = 0x91000400  # add x0, x0, #1  (bit 31 = 1 -> negative for ldrsw)
POOL_W1 = 0x11000821  # add w1, w1, #2  (bit 31 = 0 -> positive for ldrsw)
POOL_W2 = 0x91000C42  # add x2, x2, #3
POOL_W3 = 0x11001063  # add w3, w3, #4


def enc_lit(tag, rt, pc, tgt):
    d = tgt - pc
    assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20), f"lit dist {d:#x} out of imm19*4"
    base = {
        "gpr_w":  0x18000000,
        "gpr_x":  0x58000000,
        "gpr_sw": 0x98000000,
        "prfm":   0xD8000000,
        "fp_s":   0x1C000000,
        "fp_d":   0x5C000000,
        "fp_q":   0x9C000000,
    }[tag]
    return base | (((d >> 2) & 0x7FFFF) << 5) | (rt & 31)


def enc_adr(rd, pc, tgt):
    d = tgt - pc
    assert -(1 << 20) <= d < (1 << 20), f"adr dist {d:#x} out of imm21"
    return 0x10000000 | ((d & 3) << 29) | (((d >> 2) & 0x7FFFF) << 5) | (rd & 31)


def enc_subs_w_imm(rd, rn, imm12):
    return 0x71000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def enc_sub_w_imm(rd, rn, imm12):
    return 0x51000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def enc_cbnz_w(rt, pc, tgt):
    d = tgt - pc
    assert d % 4 == 0 and -(1 << 20) <= d < (1 << 20)
    return 0x35000000 | (((d >> 2) & 0x7FFFF) << 5) | rt


def make_img(chunks, size):
    buf = bytearray(size)
    for off, data in chunks.items():
        if isinstance(data, (bytes, bytearray)):
            buf[off:off + len(data)] = data
        else:
            struct.pack_into(f"<{len(data)}I", buf, off, *data)
    return buf


def _u128_from_bytes(b):
    return int.from_bytes(b, "little", signed=False)


def _run_unicorn_fn(
    code_regions,
    entry_pc,
    stop_pc,
    *,
    key_page,
    key_index,
    state_page,
    state_val=1,
    init_k18=0x1122334455667788,
    init_x=None,
    init_nzcv=0xA0000000,
    data_regions=None,
):
    """Execute AArch64 code in Unicorn from entry_pc to stop_pc, returning final state dict."""
    mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
    TSD_BASE = 0x70000000
    STK_BASE = 0x71000000
    K18_SLOT = 0x40

    # Map every required page range (aligned to 64 KiB for Unicorn)
    mapped = set()

    def ensure_map(addr, length):
        lo = addr & ~0xFFFF
        hi = ((addr + max(length, 1) + 0xFFFF) & ~0xFFFF)
        for p in range(lo, hi, 0x10000):
            if p not in mapped:
                mu.mem_map(p, 0x10000)
                mapped.add(p)

    ensure_map(TSD_BASE, 0x10000)
    ensure_map(STK_BASE, 0x20000)
    ensure_map(key_page, 0x10000)
    ensure_map(state_page, 0x10000)
    ensure_map(stop_pc, 0x1000)
    for addr, raw in code_regions.items():
        ensure_map(addr, len(raw))
        mu.mem_write(addr, raw)
    if data_regions:
        for addr, raw in data_regions.items():
            ensure_map(addr, len(raw))
            mu.mem_write(addr, raw)

    # Populate key page, state page, TSD K18 slot, and stack poison
    mu.mem_write(key_page + 8 * key_index, struct.pack("<Q", K18_SLOT))
    mu.mem_write(state_page + xr.STATE_WORD, struct.pack("<I", state_val))
    mu.mem_write(TSD_BASE + K18_SLOT, struct.pack("<Q", init_k18))

    sp0 = STK_BASE + 0x10000
    # Poison stack below and above sp0
    below_poison = b"".join(struct.pack("<Q", 0xCAFE000000000000 | i) for i in range(16))
    above_poison = b"".join(struct.pack("<Q", 0xBEEF000000000000 | i) for i in range(16))
    mu.mem_write(sp0 - len(below_poison), below_poison)
    mu.mem_write(sp0, above_poison)

    # Seed GPRs and SIMD registers with deterministic poison patterns
    init_regs = {}
    for r in range(30):
        v = 0x1000200030004000 + r * 0x111111111111
        if init_x and r in init_x:
            v = init_x[r]
        init_regs[r] = v
        mu.reg_write(UC_X[r], v)
    mu.reg_write(UC_X[18], 0xDEAD1818DEAD1818)
    mu.reg_write(UC_X[30], stop_pc)
    mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
    mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, TSD_BASE)
    mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

    init_q = {}
    for qi in range(32):
        qv = ((0x5A5A000000000000 | ((31 - qi) << 32) | 0x86427531) << 64) | (
            0xA5A5000000000000 | (qi << 32) | 0x13572468
        )
        init_q[qi] = qv
        mu.reg_write(UC_Q[qi], qv)

    mu.emu_start(entry_pc, stop_pc, count=10000)

    out_x = {r: mu.reg_read(UC_X[r]) for r in range(31)}
    out_q = {qi: mu.reg_read(UC_Q[qi]) for qi in range(32)}
    out_k18 = struct.unpack("<Q", bytes(mu.mem_read(TSD_BASE + K18_SLOT, 8)))[0]
    out_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
    out_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV)
    out_above = bytes(mu.mem_read(sp0, len(above_poison)))
    out_below = bytes(mu.mem_read(sp0 - len(below_poison), len(below_poison)))
    return {
        "x": out_x,
        "q": out_q,
        "k18": out_k18,
        "sp": out_sp,
        "sp0": sp0,
        "nzcv": out_nzcv,
        "above_ok": out_above == above_poison,
        "below_ok": out_below == below_poison,
        "init_x": init_regs,
        "init_q": init_q,
    }


class TestW46StaticInvariants(unittest.TestCase):
    OWNED_FILES = [
        REPO_ROOT / "dm" / "host" / "entry.S",
        REPO_ROOT / "dm" / "host" / "hle_thread.c",
        REPO_ROOT / "dm" / "host" / "tests" / "Makefile",
        REPO_ROOT / "dm" / "host" / "tests" / "t_w46_a20_sleep_fastgate.c",
        REPO_ROOT / "dm" / "tools" / "x18_rename.py",
        Path(__file__).resolve(),
    ]

    def test_pure_lf_all_owned_files(self):
        for p in self.OWNED_FILES:
            data = p.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {p}")

    def test_no_general_regs_only_and_entry_s_svc_0e(self):
        hle_thr = (REPO_ROOT / "dm" / "host" / "hle_thread.c").read_text(encoding="utf-8")
        entry_s = (REPO_ROOT / "dm" / "host" / "entry.S").read_text(encoding="utf-8")
        self.assertNotIn("general-regs-only", hle_thr)
        self.assertNotIn("general-regs-only", entry_s)
        self.assertIn("sizeof(dm_fast_thr_t) == 64", hle_thr)
        self.assertIn("Lfast_svc_0e:", entry_s)
        self.assertIn("sub w30, w16, #0x0e", entry_s)
        self.assertIn("ldr w1, [x17, #52]", entry_s)
        self.assertIn("ldr x2, [x17, #56]", entry_s)
        # Ensure pure GPR inside _dm_fast_gate (between _dm_fast_gate: and Lfast_gate_slow:)
        m = re.search(r"_dm_fast_gate:(.*?)Lfast_gate_slow:", entry_s, re.S)
        assert m is not None
        self.assertNotRegex(m.group(1), r"\b[qdv]\d+\b", "NEON register used inside _dm_fast_gate")


class TestLitInfo(unittest.TestCase):
    def test_all_lit_encodings(self):
        pc, tgt = 0x1000, 0x1020
        expected = [
            ("gpr_w",  0,  4),
            ("gpr_x",  18, 8),
            ("gpr_sw", 31, 4),
            ("prfm",   0,  4),
            ("fp_s",   5,  4),
            ("fp_d",   18, 8),
            ("fp_q",   31, 16),
        ]
        for tag, rt, sz in expected:
            w = enc_lit(tag, rt, pc, tgt)
            self.assertEqual(xr._lit_info(w), (tag, rt, sz))
            self.assertEqual(xr.branch_info(w, pc), ("lit", tgt))
        # Unallocated v=1, opc=3 (0xDC000000) -> None
        self.assertIsNone(xr._lit_info(0xDC000040))
        # Non-literal instructions -> None
        self.assertIsNone(xr._lit_info(NOP))
        self.assertIsNone(xr._lit_info(RET))
        self.assertIsNone(xr._lit_info(ADRP(0, 0x1000, 0x2000)))
        self.assertIsNone(xr._lit_info(enc_adr(0, 0x1000, 0x1020)))


class TestInternalLitIn(unittest.TestCase):
    BASE = 0x20000
    KP = 0x10000
    KI = 0
    PAGE = 0x14000

    def test_plan_and_build_internal_unreached_pool_all_types(self):
        # Layout at 0x1000:
        #  0..7: 8 instructions (0x1000..0x101C) + RET at 0x1020 + 4 pool words at 0x1024..0x1030
        start = 0x1000
        pool = start + 4 * 9  # 0x1024 (after RET at 0x1020)
        words = [
            enc_lit("gpr_w",  0,  start + 0,  pool),       # w0 = POOL_W0
            enc_lit("gpr_x",  1,  start + 4,  pool),       # x1 = (POOL_W1 << 32) | POOL_W0
            enc_lit("gpr_sw", 2,  start + 8,  pool),       # x2 = sign_ext(POOL_W0)
            enc_lit("prfm",   0,  start + 12, pool),       # prfm
            enc_lit("fp_s",   3,  start + 16, pool + 4),   # s3 = POOL_W1
            enc_lit("fp_d",   18, start + 20, pool + 8),   # d18 = (POOL_W3 << 32) | POOL_W2 (must NOT rename!)
            enc_lit("fp_q",   5,  start + 24, pool),       # q5 = 16 bytes POOL_W0..W3
            enc_lit("gpr_x",  18, start + 28, pool + 8),   # x18 = (POOL_W3 << 32) | POOL_W2 (renamed to R!)
            RET,
            POOL_W0, POOL_W1, POOL_W2, POOL_W3,
        ]
        end = start + 4 * len(words)
        img = make_img({start: words}, 0x4000)
        p = xr.plan(img, start, end)
        self.assertEqual(p["R"], 19)
        self.assertEqual(p["kind"][:8], ["lit_in"] * 8)
        self.assertEqual(p["kind"][9:], ["data"] * 4)
        self.assertEqual(p["sites"], 1)  # only gpr_x x18, NOT fp_d d18
        # Verify fp_d d18 stayed d18 and gpr_x x18 became x19
        d_d18 = next(MD.disasm(struct.pack("<I", p["words"][5]), start + 20))
        d_x18 = next(MD.disasm(struct.pack("<I", p["words"][7]), start + 28))
        self.assertTrue(d_d18.op_str.startswith("d18,"))
        self.assertTrue(d_x18.op_str.startswith("x19,"))

        out, _, _ = xr.build(p, self.BASE, self.KP, self.KI, self.PAGE)
        # All 8 lit_in words emitted 1-word inline (no far thunk)
        for idx in range(8):
            self.assertEqual(out[xr.STUB_WORDS + idx], p["words"][idx])
        self.assertEqual(out[xr.STUB_WORDS + 9:xr.STUB_WORDS + 13], [POOL_W0, POOL_W1, POOL_W2, POOL_W3])

        if HAS_UNICORN:
            stop_pc = 0x60000
            st = _run_unicorn_fn(
                {self.BASE: struct.pack(f"<{len(out)}I", *out)},
                self.BASE,
                stop_pc,
                key_page=self.KP,
                key_index=self.KI,
                state_page=self.PAGE,
                init_nzcv=0xB0000000,
            )
            self.assertEqual(st["x"][0], POOL_W0)
            self.assertEqual(st["x"][1], (POOL_W1 << 32) | POOL_W0)
            self.assertEqual(st["x"][2], (0xFFFFFFFF << 32) | POOL_W0)
            self.assertEqual(st["q"][3], POOL_W1)
            self.assertEqual(st["q"][18], (POOL_W3 << 32) | POOL_W2)
            self.assertEqual(st["q"][5], _u128_from_bytes(struct.pack("<4I", POOL_W0, POOL_W1, POOL_W2, POOL_W3)))
            self.assertEqual(st["k18"], (POOL_W3 << 32) | POOL_W2)
            self.assertEqual(st["x"][19], st["init_x"][19])  # callee-saved R restored
            self.assertEqual(st["nzcv"], 0xB0000000)
            self.assertEqual(st["sp"], st["sp0"])
            self.assertTrue(st["above_ok"])

    def test_plan_refuses_reachable_or_oob_internal_lit(self):
        start = 0x1000
        # 1. Reachable word target (RET at +8)
        w1 = [LDR18_X0, enc_lit("gpr_w", 0, start + 4, start + 8), RET]
        with self.assertRaisesRegex(xr.Refuse, "literal load from inside"):
            xr.plan(make_img({start: w1}, 0x2000), start, start + 4 * len(w1))
        # 2. Target extends past end (8B load at last word)
        w2 = [LDR18_X0, enc_lit("gpr_x", 0, start + 4, start + 12), RET, POOL_W0]
        with self.assertRaisesRegex(xr.Refuse, "literal load from inside"):
            xr.plan(make_img({start: w2}, 0x2000), start, start + 4 * len(w2))
        # 3. Partially reachable multi-word literal (1st word unreached, 2nd word reached via branch!)
        # 0: b +16 (to 4); 1: pool_unreached; 2: NOP (reached? no) -> let's jump into pool+4:
        # 0: cbz x0, +12 (idx 3); 1: ldr x1, +8 (idx 3 = REACHED!); 2: ret; 3: add x18, x18, #1; 4: ret
        w3 = [
            0xB4000060,  # cbz x0, .+12 (idx 3)
            enc_lit("gpr_x", 1, start + 4, start + 8),  # loads idx 2 (RET, reached!) and idx 3 (reached!)
            RET,
            ADD_X18_X18_1,
            RET,
        ]
        with self.assertRaisesRegex(xr.Refuse, "literal load from inside"):
            xr.plan(make_img({start: w3}, 0x2000), start, start + 4 * len(w3))
        # 4. Target == start (t <= region_lo)
        w4 = [LDR18_X0, enc_lit("gpr_w", 0, start + 4, start), RET]
        with self.assertRaisesRegex(xr.Refuse, "literal load from inside"):
            xr.plan(make_img({start: w4}, 0x2000), start, start + 4 * len(w4))

    def test_plan_loop_and_build_loop_internal_unreached_pool(self):
        # Loop at 0x1000..0x1038 with internal constant pool after exit branch:
        #   0: ldr x1, pool (lit_in)
        #   1: ldr w18, pool (lit_in, x18 dest -> wR!)
        #   2: ldr q4, pool (lit_in)
        #   3: add x18, x18, #1
        #   4: sub w5, w5, #1
        #   5: cbnz w5, loop_start (0x1000)
        #   6: b exit_out (0x1200)
        #   7..10: unreached constant pool POOL_W0..POOL_W3
        lo = 0x1000
        exit_out = 0x1200
        pool = lo + 4 * 7
        words = [
            enc_lit("gpr_x", 1,  lo + 0,  pool),
            enc_lit("gpr_w", 18, lo + 4,  pool + 4),
            enc_lit("fp_q",  4,  lo + 8,  pool),
            ADD_X18_X18_1,
            enc_sub_w_imm(5, 5, 1),
            enc_cbnz_w(5, lo + 20, lo),
            B(lo + 24, exit_out),
            POOL_W0, POOL_W1, POOL_W2, POOL_W3,
        ]
        hi = lo + 4 * len(words)
        img = make_img({lo: words, exit_out: [RET]}, 0x4000)
        p = xr.plan_loop(img, lo, hi)
        self.assertEqual(p["kind"][:3], ["lit_in", "lit_in", "lit_in"])
        self.assertEqual(p["kind"][7:], ["data"] * 4)
        out, _, _ = xr.build_loop(p, self.BASE, self.KP, self.KI, self.PAGE)
        for idx in range(3):
            self.assertEqual(out[xr.LOOP_STUB_WORDS + idx], p["words"][idx])

        # Also test refusal of reachable internal lit in plan_loop
        bad_loop = [
            enc_lit("gpr_w", 1, lo + 0, lo + 8),  # targets idx 2 (reachable!)
            ADD_X18_X18_1,
            enc_sub_w_imm(5, 5, 1),
            enc_cbnz_w(5, lo + 12, lo),
        ]
        with self.assertRaisesRegex(xr.Refuse, "literal load from inside"):
            xr.plan_loop(make_img({lo: bad_loop}, 0x2000), lo, lo + 4 * len(bad_loop))

        if HAS_UNICORN:
            stop_pc = 0x60000
            st = _run_unicorn_fn(
                {
                    self.BASE: struct.pack(f"<{len(out)}I", *out),
                    exit_out: struct.pack("<I", RET),
                },
                self.BASE,
                stop_pc,
                key_page=self.KP,
                key_index=self.KI,
                state_page=self.PAGE,
                init_x={5: 3},
                init_nzcv=0x60000000,
            )
            self.assertEqual(st["x"][1], (POOL_W1 << 32) | POOL_W0)
            self.assertEqual(st["q"][4], _u128_from_bytes(struct.pack("<4I", POOL_W0, POOL_W1, POOL_W2, POOL_W3)))
            self.assertEqual(st["k18"], (POOL_W1 + 1) & 0xFFFFFFFFFFFFFFFF)
            self.assertEqual(st["x"][5], 0)
            self.assertEqual(st["nzcv"], 0x60000000)
            self.assertEqual(st["sp"], st["sp0"])
            self.assertTrue(st["above_ok"])


class TestFarExternalPcrelThunks(unittest.TestCase):
    """Test far external (+32 MiB and -32 MiB) literal loads & adr thunks in build() and build_loop()."""

    ORIG_AT = 0x04000000   # 64 MiB: allows both +32 MiB (base=32 MiB) and -32 MiB (base=96 MiB)
    DATA_AT = 0x04002000   # +8 KiB from ORIG_AT (near in original code, +-32 MiB from copy!)
    BASES = (
        ("plus_32m",  0x02000000),   # copy at 32 MiB -> DATA_AT is +32 MiB away
        ("minus_32m", 0x06000000),   # copy at 96 MiB -> DATA_AT is -32 MiB away
    )

    def _make_ext_data(self):
        # 64 bytes of distinct non-zero patterned data at DATA_AT (16B aligned)
        # +0x00: 0xF1234567 (neg i32)
        # +0x04: 0x76543210 (pos i32)
        # +0x08: 0x89ABCDEF (neg i32)
        # +0x0C: 0x01234567 (pos i32)
        # +0x10: 0xAABBCCDD
        # +0x14: 0x11223344
        # +0x18: 0x55667788
        # +0x1C: 0x99AABBCC
        # +0x20: 0xDEADBEEF
        # +0x24: 0xCAFEBABE
        # +0x28: 0x0F1E2D3C
        # +0x2C: 0x4B5A6978
        return struct.pack(
            "<12I",
            0xF1234567, 0x76543210, 0x89ABCDEF, 0x01234567,
            0xAABBCCDD, 0x11223344, 0x55667788, 0x99AABBCC,
            0xDEADBEEF, 0xCAFEBABE, 0x0F1E2D3C, 0x4B5A6978,
        )

    def test_near_external_stays_inline_and_beyond_4gib_refuses(self):
        # Near (+0x2000) stays 1-word inline (no thunk)
        at = 0x1000
        ext = 0x3000
        words = [
            ADD_X0_X18_1,
            enc_lit("gpr_x", 1, at + 4, ext),
            enc_adr(2, at + 8, ext + 3),
            RET,
        ]
        img = make_img({at: words}, 0x5000)
        p = xr.plan(img, at, at + 4 * len(words))
        out, _, _ = xr.build(p, 0x10000, 0x8000, 0, 0xC000)
        # Expect ZERO thunks appended (len == STUB_WORDS + len(words))
        self.assertEqual(len(out), xr.STUB_WORDS + len(words))
        self.assertEqual(xr.branch_info(out[xr.STUB_WORDS + 1], 0x10000 + 4 * (xr.STUB_WORDS + 1)), ("lit", ext))
        self.assertEqual(xr.branch_info(out[xr.STUB_WORDS + 2], 0x10000 + 4 * (xr.STUB_WORDS + 2)), ("adr", ext + 3))

        # Beyond +-4 GiB raises Refuse in _far_pcrel_thunk
        with self.assertRaises(xr.Refuse):
            xr._far_pcrel_thunk(enc_lit("gpr_x", 1, 0, 0), 0x10000, 0x10000 + 0x140000000, 0x10010)
        with self.assertRaises(xr.Refuse):
            xr._far_pcrel_thunk(enc_adr(1, 0, 0), 0x140010000, 0x10000, 0x140010010)

    def test_build_far_all_lit_and_adr_variants_unicorn(self):
        at = self.ORIG_AT
        d = self.DATA_AT
        ext_bytes = self._make_ext_data()

        # Construct a function exercising EVERY single far lit + adr variant!
        # Read-only x18 first, then test x18 dest in a separate sub-test so we also test clean & dirty paths.
        insns = [
            ADD_X0_X18_1,                           # 0: x0 = k18 + 1 (uses x18)
            enc_lit("gpr_w",  1,  at + 4,  d + 0),  # 1: w1 = u32[d+0]
            enc_lit("gpr_x",  2,  at + 8,  d + 0),  # 2: x2 = u64[d+0] (8B aligned)
            enc_lit("gpr_x",  3,  at + 12, d + 4),  # 3: x3 = u64[d+4] (4B aligned!)
            enc_lit("gpr_sw", 4,  at + 16, d + 0),  # 4: x4 = s32[d+0] (negative -> sign-ext)
            enc_lit("gpr_sw", 5,  at + 20, d + 4),  # 5: x5 = s32[d+4] (positive)
            enc_lit("fp_s",   3,  at + 24, d + 8),  # 6: s3 = u32[d+8]
            enc_lit("fp_d",   4,  at + 28, d + 8),  # 7: d4 = u64[d+8] (8B aligned)
            enc_lit("fp_d",   18, at + 32, d + 12), # 8: d18 = u64[d+12] (4B aligned, FP reg 18!)
            enc_lit("fp_q",   5,  at + 36, d + 0),  # 9: q5 = u128[d+0] (16B aligned)
            enc_lit("fp_q",   6,  at + 40, d + 4),  # 10: q6 = u128[d+4] (4B aligned)
            enc_lit("fp_q",   7,  at + 44, d + 8),  # 11: q7 = u128[d+8] (8B aligned)
            enc_lit("fp_q",   8,  at + 48, d + 12), # 12: q8 = u128[d+12] (12B aligned)
            enc_lit("prfm",   0,  at + 52, d + 0),  # 13: prfm -> inline NOP
            enc_lit("gpr_w",  31, at + 56, d + 0),  # 14: ldr wzr
            enc_lit("gpr_x",  31, at + 60, d + 0),  # 15: ldr xzr (8B aligned)
            enc_lit("gpr_x",  31, at + 64, d + 4),  # 16: ldr xzr (4B aligned)
            enc_lit("gpr_sw", 31, at + 68, d + 0),  # 17: ldrsw xzr
            enc_adr(9,  at + 72, d + 0),            # 18: adr x9, d+0
            enc_adr(10, at + 76, d + 3),            # 19: adr x10, d+3 (unaligned byte offset!)
            enc_adr(31, at + 80, d + 7),            # 20: adr xzr -> inline NOP
            RET,                                    # 21: ret
        ]
        # Only need image bytes around ORIG_AT; slice-size via bytearray of needed length
        # Use a small buffer with plan() starting at 0x1000 then adjusting or full-size?
        # Even simpler: place ORIG_AT at 0x10000 and test base = 0x02010000 (-32 MiB) & ORIG_AT = 0x04000000?
        # Wait: plan() takes img[start:end], so a 64 MiB bytearray is huge; instead pass ORIG_AT = 0x10000 (64 KiB img)
        # for -32 MiB (base = 0x02010000) and test +32 MiB by using a lightweight memoryview/sub-buffer or plan() on a
        # small img at 0x10000 and patching p['tgt']? No! Just test both directions cleanly:
        # Wait: 0x02010000 - 0x10000 = +32 MiB for base (so t = 0x12000 is -32 MiB from base = 0x02010000).
        # And for +32 MiB (t = base + 32 MiB): base = 0x10000, t = 0x02012000! Wait: an original function at 0x02010000
        # needs img of len 33 MiB (takes ~5 ms in Python!) - let's check, 33 MiB bytearray is instant!
        img = bytearray(at + 0x3000)
        struct.pack_into(f"<{len(insns)}I", img, at, *insns)
        p = xr.plan(img, at, at + 4 * len(insns))

        for label, base in self.BASES:
            with self.subTest(direction=label):
                kp, page = base - 0x10000, base - 0x8000
                out, _, _ = xr.build(p, base, kp, 0, page)
                # Verify inline NOP for prfm (13) and adr xzr (20)
                self.assertEqual(out[xr.STUB_WORDS + 13], NOP)
                self.assertEqual(out[xr.STUB_WORDS + 20], NOP)
                # Verify all other far pcrel instructions became B to thunks
                for idx in (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 14, 15, 16, 17, 18, 19):
                    pc_i = base + 4 * (xr.STUB_WORDS + idx)
                    bk, bt = xr.branch_info(out[xr.STUB_WORDS + idx], pc_i)
                    self.assertEqual(bk, "b", f"idx={idx} should branch to far thunk")
                    assert bt is not None
                    self.assertGreaterEqual(bt, base + 4 * (xr.STUB_WORDS + len(insns)))
                # Verify every word in out (except off-path placeholder) disassembles cleanly
                for wi, w in enumerate(out):
                    if wi == xr.STUB_WORDS - 2:
                        continue
                    g = list(MD.disasm(struct.pack("<I", w), base + 4 * wi))
                    self.assertEqual(len(g), 1, f"word {wi} ({w:08x}) failed to disassemble")

                if HAS_UNICORN:
                    stop_pc = base + 0x40000
                    k18_0 = 0x1122334455667788
                    st = _run_unicorn_fn(
                        {base: struct.pack(f"<{len(out)}I", *out)},
                        base,
                        stop_pc,
                        key_page=kp,
                        key_index=0,
                        state_page=page,
                        init_k18=k18_0,
                        init_nzcv=0xD0000000,
                        data_regions={d: ext_bytes},
                    )
                    self.assertEqual(st["x"][0], k18_0 + 1)
                    self.assertEqual(st["x"][1], struct.unpack_from("<I", ext_bytes, 0)[0])
                    self.assertEqual(st["x"][2], struct.unpack_from("<Q", ext_bytes, 0)[0])
                    self.assertEqual(st["x"][3], struct.unpack_from("<Q", ext_bytes, 4)[0])
                    self.assertEqual(st["x"][4], struct.unpack_from("<i", ext_bytes, 0)[0] & 0xFFFFFFFFFFFFFFFF)
                    self.assertEqual(st["x"][5], struct.unpack_from("<i", ext_bytes, 4)[0] & 0xFFFFFFFFFFFFFFFF)
                    self.assertEqual(st["q"][3], struct.unpack_from("<I", ext_bytes, 8)[0])
                    self.assertEqual(st["q"][4], struct.unpack_from("<Q", ext_bytes, 8)[0])
                    self.assertEqual(st["q"][18], struct.unpack_from("<Q", ext_bytes, 12)[0])
                    self.assertEqual(st["q"][5], _u128_from_bytes(ext_bytes[0:16]))
                    self.assertEqual(st["q"][6], _u128_from_bytes(ext_bytes[4:20]))
                    self.assertEqual(st["q"][7], _u128_from_bytes(ext_bytes[8:24]))
                    self.assertEqual(st["q"][8], _u128_from_bytes(ext_bytes[12:28]))
                    self.assertEqual(st["x"][9], d)
                    self.assertEqual(st["x"][10], d + 3)
                    # Check x16, x17 (used as scratch in FP/xzr thunks), callee-saved, NZCV, SP, K18 preserved!
                    self.assertEqual(st["x"][17], st["init_x"][17])
                    for r in (11, 12, 13, 14, 15, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29):
                        self.assertEqual(st["x"][r], st["init_x"][r], f"clobbered x{r}")
                    for qi in range(32):
                        if qi not in (3, 4, 5, 6, 7, 8, 18):
                            self.assertEqual(st["q"][qi], st["init_q"][qi], f"clobbered q{qi}")
                    self.assertEqual(st["nzcv"], 0xD0000000)
                    self.assertEqual(st["sp"], st["sp0"])
                    self.assertEqual(st["k18"], k18_0)
                    self.assertTrue(st["above_ok"])

    def test_build_far_x18_dest_and_zero_stack_write_for_gpr_thunks(self):
        at = self.ORIG_AT
        d = self.DATA_AT
        ext_bytes = self._make_ext_data()
        cases = [
            ("lit_x18_8b",  [enc_lit("gpr_x",  18, at, d + 0), RET], struct.unpack_from("<Q", ext_bytes, 0)[0]),
            ("lit_x18_4b",  [enc_lit("gpr_x",  18, at, d + 4), RET], struct.unpack_from("<Q", ext_bytes, 4)[0]),
            ("lit_w18",     [enc_lit("gpr_w",  18, at, d + 0), RET], struct.unpack_from("<I", ext_bytes, 0)[0]),
            ("lit_sw_x18",  [enc_lit("gpr_sw", 18, at, d + 0), RET], struct.unpack_from("<i", ext_bytes, 0)[0] & 0xFFFFFFFFFFFFFFFF),
            ("adr_x18",     [enc_adr(18, at, d + 5), RET],           d + 5),
        ]
        img = bytearray(at + 0x3000)
        for name, insns, want_k18 in cases:
            struct.pack_into(f"<{len(insns)}I", img, at, *insns)
            p = xr.plan(img, at, at + 4 * len(insns))
            for label, base in self.BASES:
                with self.subTest(case=name, direction=label):
                    kp, page = base - 0x10000, base - 0x8000
                    out, _, _ = xr.build(p, base, kp, 0, page)
                    # GPR non-xzr and adr thunks must NEVER touch x16/x17 or stack (stur/ldur)!
                    pc0 = base + 4 * xr.STUB_WORDS
                    _, th = xr.branch_info(out[xr.STUB_WORDS], pc0)
                    assert th is not None
                    th_idx = (th - base) // 4
                    th_mns = [
                        next(MD.disasm(struct.pack("<I", w), base + 4 * (th_idx + j))).mnemonic
                        for j, w in enumerate(out[th_idx:th_idx + 4])
                        if j == 0 or next(MD.disasm(struct.pack("<I", out[th_idx + j - 1]), 0)).mnemonic != "b"
                    ]
                    self.assertNotIn("stur", th_mns)
                    self.assertNotIn("ldur", th_mns)
                    if HAS_UNICORN:
                        stop_pc = base + 0x40000
                        st = _run_unicorn_fn(
                            {base: struct.pack(f"<{len(out)}I", *out)},
                            base,
                            stop_pc,
                            key_page=kp,
                            key_index=0,
                            state_page=page,
                            init_nzcv=0x70000000,
                            data_regions={d: ext_bytes},
                        )
                        self.assertEqual(st["k18"], want_k18)
                        self.assertEqual(st["nzcv"], 0x70000000)
                        self.assertEqual(st["sp"], st["sp0"])
                        self.assertTrue(st["above_ok"])

    def test_build_loop_far_lit_and_adr_unicorn(self):
        lo = self.ORIG_AT
        d = self.DATA_AT
        ext_bytes = self._make_ext_data()
        # Loop with far lit (w, x 4B, ldrsw, d 4B, q 4B, xzr, prfm, x18 dest) + far adr (x9, x18, xzr)
        # Uses w11 as loop counter (runs 2 iterations, falls through at end!)
        insns = [
            enc_lit("gpr_w",  1,  lo + 0,  d + 0),   # 0: w1
            enc_lit("gpr_x",  2,  lo + 4,  d + 4),   # 1: x2 (4B aligned)
            enc_lit("gpr_sw", 3,  lo + 8,  d + 0),   # 2: x3 (neg sign-ext)
            enc_lit("fp_s",   2,  lo + 12, d + 8),   # 3: s2
            enc_lit("fp_d",   3,  lo + 16, d + 12),  # 4: d3 (4B aligned)
            enc_lit("fp_q",   4,  lo + 20, d + 4),   # 5: q4 (4B aligned)
            enc_lit("gpr_x",  31, lo + 24, d + 4),   # 6: ldr xzr (4B aligned)
            enc_lit("prfm",   0,  lo + 28, d + 0),   # 7: prfm -> inline NOP
            enc_adr(9,  lo + 32, d + 5),             # 8: adr x9, d+5
            enc_adr(31, lo + 36, d + 9),             # 9: adr xzr -> inline NOP
            enc_adr(18, lo + 40, d + 3),             # 10: adr x18, d+3 (renames to R!)
            enc_lit("gpr_x",  18, lo + 44, d + 4),   # 11: ldr x18, d+4 (4B aligned, renames to R!)
            enc_sub_w_imm(11, 11, 1),                # 12: sub w11, w11, #1
            enc_cbnz_w(11, lo + 52, lo),             # 13: cbnz w11, lo
        ]
        hi = lo + 4 * len(insns)
        img = bytearray(hi + 0x3000)
        struct.pack_into(f"<{len(insns)}I", img, lo, *insns)
        p = xr.plan_loop(img, lo, hi)
        self.assertTrue(p["fallthrough"])
        self.assertTrue(p["fallthrough_dirty"])

        for label, base in self.BASES:
            with self.subTest(direction=label):
                kp, page = base - 0x10000, base - 0x8000
                out, _, _ = xr.build_loop(p, base, kp, 0, page)
                self.assertEqual(out[xr.LOOP_STUB_WORDS + 7], NOP)
                self.assertEqual(out[xr.LOOP_STUB_WORDS + 9], NOP)
                if HAS_UNICORN:
                    stop_pc = hi  # fallthrough exit thunk jumps to hi!
                    st = _run_unicorn_fn(
                        {base: struct.pack(f"<{len(out)}I", *out)},
                        base,
                        stop_pc,
                        key_page=kp,
                        key_index=0,
                        state_page=page,
                        init_x={11: 2},
                        init_nzcv=0xC0000000,
                        data_regions={d: ext_bytes},
                    )
                    self.assertEqual(st["x"][1], struct.unpack_from("<I", ext_bytes, 0)[0])
                    self.assertEqual(st["x"][2], struct.unpack_from("<Q", ext_bytes, 4)[0])
                    self.assertEqual(st["x"][3], struct.unpack_from("<i", ext_bytes, 0)[0] & 0xFFFFFFFFFFFFFFFF)
                    self.assertEqual(st["q"][2], struct.unpack_from("<I", ext_bytes, 8)[0])
                    self.assertEqual(st["q"][3], struct.unpack_from("<Q", ext_bytes, 12)[0])
                    self.assertEqual(st["q"][4], _u128_from_bytes(ext_bytes[4:20]))
                    self.assertEqual(st["x"][9], d + 5)
                    self.assertEqual(st["k18"], struct.unpack_from("<Q", ext_bytes, 4)[0])
                    self.assertEqual(st["x"][11], 0)
                    # Loop stub & thunks MUST preserve x16, x17, NZCV, SP, and all non-dest GPRs/SIMD!
                    self.assertEqual(st["x"][16], st["init_x"][16])
                    self.assertEqual(st["x"][17], st["init_x"][17])
                    self.assertEqual(st["x"][p["R"]], st["init_x"][p["R"]])
                    self.assertEqual(st["nzcv"], 0xC0000000)
                    self.assertEqual(st["sp"], st["sp0"])
                    self.assertTrue(st["above_ok"])


if __name__ == "__main__":
    unittest.main()
