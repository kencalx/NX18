"""Wave 13A verification for dm/tools/x18_rename.py and dm/tools/patch_nso.py:
- Z3 SMT formal bit-vector proofs for +16 [sp, #imm] re-encoding (all load/store/pair/add/mov forms),
  LDR_POST encoding, and loop stub/exit stack-pointer balance & non-overlap.
- Soundness / negative refusal tests for resolve_adr_switches() and plan_loop().
- Unicorn 2.1.4 live ARM64 execution across >= 1,600 randomized trials covering:
  * Suite A (300 trials): adr-anchored ldrb/ldrh/ldrsw switch tables (hoisted adrp+add, mov index copy,
    b.hi/b.hs/b.ls and bitmask guards) with whole-function x18_rename.plan() + build().
  * Suite B (500 trials): single-entry call-free loop regions (plan_loop + build_loop) with live
    randomized x16, x17, and NZCV flags across entry and exits, dirty & clean exits, fall-through,
    back-edge to L_lo, +16 [sp] shifts + combined ldr/str x18, [sp, #off], tpidr_el0/tpidrro_el0,
    and fixed-FP x29 scavenging inside loops (DM_X18_RENAME=0 and 1).
  * Suite C (200 trials): end-to-end patch_nso.py build-ID-free DM_X18_AUTO auto-discovery on a
    synthetic NRO (both whole-function and loop-region), DM_X18_AUTO=0 opt-out, and Unicorn
    execution comparing DM_X18_RENAME=0 vs DM_X18_RENAME=1.
  * Suite D (600 trials = 200 x 3 real extracted Ocarina of Time v131072 kernels when present):
    - hclObjectSpaceDeformerCpu loop 0x1cc8cbc..0x1cc9acc (134 x18 sites, 2 live adr switches)
    - 0x1b5d240 switch loop 0x1b5d36c..0x1b61858 (387 x18 sites, 4 live adr switches, 80 sp shifts)
    - BaseProcExecutor loop 0x69147c..0x691be0 (101 x18 sites, [sp, #0x4c/#0x50], 8 fp->sp rewrites)
"""
import importlib
import os
import pathlib
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import x18_rename as xr  # noqa: E402
from nso_asm import ADDI, ADRP, B, BL, LDP, LDP_POST, LDRX, MOVX, NOP, STP, STP_PRE, STRX, SUBI  # noqa: E402
from test_nso_match import image  # noqa: E402

try:
    z3 = importlib.import_module('z3')
except ImportError:
    z3 = None

try:
    uc = importlib.import_module('unicorn')
    arm = importlib.import_module('unicorn.arm64_const')
except ImportError:
    uc = arm = None

MD = xr.disassembler()
RET = xr.RET
OOT_MAIN = pathlib.Path(r'D:\Antigravity\work\oot-nup\exefs\main')


def adr(rd, frm, to):
    d = to - frm
    return 0x10000000 | rd | ((d & 3) << 29) | (((d >> 2) & 0x7FFFF) << 5)


def b_cond(cond, frm, to):
    d = (to - frm) // 4
    return 0x54000000 | ((d & 0x7FFFF) << 5) | cond


def cbz_w(rt, frm, to):
    d = (to - frm) // 4
    return 0x34000000 | ((d & 0x7FFFF) << 5) | rt


def cbnz_w(rt, frm, to):
    d = (to - frm) // 4
    return 0x35000000 | ((d & 0x7FFFF) << 5) | rt


def cmp_w_imm(rn, imm12):
    return 0x7100001F | ((imm12 & 0xFFF) << 10) | (rn << 5)


def sub_w_imm(rd, rn, imm12):
    return 0x51000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def add_w_imm(rd, rn, imm12):
    return 0x11000000 | ((imm12 & 0xFFF) << 10) | (rn << 5) | rd


def mov_w(rd, rm):
    return 0x2A0003E0 | (rm << 16) | rd


def and_w_imm(rd, rn, immr, imms):
    return 0x12000000 | (immr << 16) | (imms << 10) | (rn << 5) | rd


def ldrb_reg(rt, rn, rm):
    return 0x38606800 | (rm << 16) | (rn << 5) | rt


def ldrh_lsl1(rt, rn, rm):
    return 0x78607800 | (rm << 16) | (rn << 5) | rt


def ldrsw_lsl2(rt, rn, rm):
    return 0xB8A07800 | (rm << 16) | (rn << 5) | rt


def add_x_lsl2(rd, rn, rm):
    return 0x8B000800 | (rm << 16) | (rn << 5) | rd


def add_x_reg(rd, rn, rm):
    return 0x8B000000 | (rm << 16) | (rn << 5) | rd


def br_reg(rn):
    return 0xD61F0000 | (rn << 5)


def _all_gpr_ids():
    assert arm is not None
    return [getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)] + [arm.UC_ARM64_REG_X29, arm.UC_ARM64_REG_X30]


def _all_vec_ids():
    return [getattr(arm, f'UC_ARM64_REG_V{i}') for i in range(32)]


def _read_vec(mu, reg_id):
    v = mu.reg_read(reg_id)
    if isinstance(v, tuple):
        return (v[0] & 0xFFFFFFFFFFFFFFFF) | ((v[1] & 0xFFFFFFFFFFFFFFFF) << 64)
    return int(v)


def _write_vec(mu, reg_id, val128):
    lo = val128 & 0xFFFFFFFFFFFFFFFF
    hi = (val128 >> 64) & 0xFFFFFFFFFFFFFFFF
    try:
        mu.reg_write(reg_id, (lo, hi))
    except Exception:
        mu.reg_write(reg_id, val128)


# ---- Z3 SMT Formal Bit-Vector Proofs ----
@unittest.skipIf(z3 is None, 'optional SMT dependency: z3-solver')
class Z3LoopAndSpProofs(unittest.TestCase):
    def test_z3_sp_shift_effective_address_all_forms(self):
        """Prove 64-bit effective address equality orig_sp + orig_off == (orig_sp - 16) + new_off
        for every +16 sp-shift encoding class: unscaled (in-range and promoted), unsigned scaled,
        signed/non-temporal pair, and 64-bit add/sub/mov."""
        assert z3 is not None
        orig_sp = z3.BitVec('orig_sp', 64)
        loop_sp = orig_sp - z3.BitVecVal(16, 64)
        shift = z3.BitVecVal(16, 64)

        # 1a. Unscaled [sp, #simm9] staying in signed 9-bit range [-256, 255]
        simm9 = z3.BitVec('simm9', 9)
        orig_off = z3.SignExt(55, simm9)
        sp_off = orig_off + shift
        in_range = z3.And(sp_off >= -256, sp_off <= 255)
        enc_imm9 = z3.Extract(8, 0, sp_off)
        reconstructed = z3.SignExt(55, enc_imm9)
        s = z3.Solver()
        s.add(in_range, (orig_sp + orig_off) != (loop_sp + reconstructed))
        self.assertEqual(s.check(), z3.unsat, 'unscaled simm9 +16 mismatch')

        # 1b. Unscaled [sp, #simm9] promoted to unsigned scaled [sp, #imm12*sz] when sp_off > 255
        for log_sz in (0, 1, 2, 3, 4):
            sz = 1 << log_sz
            s_p = z3.Solver()
            imm12 = z3.LShR(sp_off, log_sz)
            valid = z3.And(sp_off > 255, (sp_off & (sz - 1)) == 0, z3.ULT(imm12, 4096))
            rec = z3.ZeroExt(52, z3.Extract(11, 0, imm12)) << log_sz
            s_p.add(valid, (orig_sp + orig_off) != (loop_sp + rec))
            self.assertEqual(s_p.check(), z3.unsat, f'unscaled->scaled sz={sz} mismatch')

        # 2. Unsigned scaled [sp, #uimm12*sz] for sz in (1, 2, 4, 8, 16)
        for log_sz in (0, 1, 2, 3, 4):
            sz = 1 << log_sz
            uimm12 = z3.BitVec(f'uimm12_{sz}', 12)
            orig_u = z3.ZeroExt(52, uimm12) << log_sz
            new_u = orig_u + shift
            new_imm12 = z3.LShR(new_u, log_sz)
            valid = z3.And((new_u & (sz - 1)) == 0, z3.ULT(new_imm12, 4096))
            rec = z3.ZeroExt(52, z3.Extract(11, 0, new_imm12)) << log_sz
            s_u = z3.Solver()
            s_u.add(valid, (orig_sp + orig_u) != (loop_sp + rec))
            self.assertEqual(s_u.check(), z3.unsat, f'unsigned scaled sz={sz} mismatch')

        # 3. Signed-offset / non-temporal pair [sp, #simm7*sz] for sz in (4, 8, 16)
        for log_sz in (2, 3, 4):
            sz = 1 << log_sz
            simm7 = z3.BitVec(f'simm7_{sz}', 7)
            orig_p = z3.SignExt(57, simm7) << log_sz
            new_p = orig_p + shift
            q = new_p >> log_sz
            valid = z3.And((new_p & (sz - 1)) == 0, q >= -64, q <= 63)
            rec = z3.SignExt(57, z3.Extract(6, 0, q)) << log_sz
            s_pair = z3.Solver()
            s_pair.add(valid, (orig_sp + orig_p) != (loop_sp + rec))
            self.assertEqual(s_pair.check(), z3.unsat, f'pair sz={sz} mismatch')

        # 4. 64-bit add/sub xRd, sp, #imm12 and mov xRd, sp
        imm12 = z3.BitVec('add_imm12', 12)
        for sign in (1, -1):
            orig_a = z3.ZeroExt(52, imm12) if sign > 0 else -z3.ZeroExt(52, imm12)
            new_a = orig_a + shift
            s_pos = z3.Solver()
            s_pos.add(new_a >= 0, new_a < 4096, (orig_sp + orig_a) != (loop_sp + z3.ZeroExt(52, z3.Extract(11, 0, new_a))))
            self.assertEqual(s_pos.check(), z3.unsat, f'add/sub pos sign={sign} mismatch')
            s_neg = z3.Solver()
            neg_mag = -new_a
            s_neg.add(new_a < 0, new_a > -4096, (orig_sp + orig_a) != (loop_sp - z3.ZeroExt(52, z3.Extract(11, 0, neg_mag))))
            self.assertEqual(s_neg.check(), z3.unsat, f'add/sub neg sign={sign} mismatch')

    def test_z3_loop_stub_sp_balance_alignment_and_non_overlap(self):
        """Prove stack-pointer balance, 16-byte alignment at every step, and slot non-overlap
        for the 14-word loop stub, dirty/clean exit thunks, tpidr scratch, and LDR_POST encoding."""
        assert z3 is not None
        orig_sp = z3.BitVec('orig_sp', 64)
        aligned = (orig_sp & z3.BitVecVal(0xF, 64)) == 0
        no_wrap = z3.UGE(orig_sp, z3.BitVecVal(0x100, 64))

        # Entry stub transitions
        sp_after_stp = orig_sp - 32
        sp_on_loop = sp_after_stp + 16       # ldp x16, x17, [sp], #16
        sp_off_path = sp_after_stp + 32      # ldp x16, x17, [sp], #32

        # Dirty exit thunk transitions
        sp_dirty_stp = sp_on_loop - 16
        sp_dirty_ldp = sp_dirty_stp + 16
        sp_dirty_out = sp_dirty_ldp + 16     # ldr xR, [sp], #16

        # Clean exit thunk transition
        sp_clean_out = sp_on_loop + 16       # ldr xR, [sp], #16

        # Memory slots:
        #   entry x16,x17: [sp_after_stp, sp_after_stp + 16) == [orig_sp - 32, orig_sp - 16)
        #   saved xR:      [sp_after_stp + 16, sp_after_stp + 24) == [orig_sp - 16, orig_sp - 8)
        #   dirty x16,x17: [sp_dirty_stp, sp_dirty_stp + 16) == [orig_sp - 32, orig_sp - 16)
        #   tpidr scratch: [sp_on_loop - 16, sp_on_loop - 8) == [orig_sp - 32, orig_sp - 24)
        s = z3.Solver()
        s.add(aligned, no_wrap, z3.Or(
            (sp_after_stp & 0xF) != 0,
            (sp_on_loop & 0xF) != 0,
            (sp_dirty_stp & 0xF) != 0,
            sp_on_loop != orig_sp - 16,
            sp_off_path != orig_sp,
            sp_dirty_out != orig_sp,
            sp_clean_out != orig_sp,
            # Non-overlap of saved xR [orig_sp-16, orig_sp-8) vs x16/x17 [orig_sp-32, orig_sp-16)
            z3.UGT(sp_after_stp + 16, sp_on_loop),
            z3.UGT(sp_dirty_stp + 16, sp_on_loop),
            # Non-overlap of tpidr scratch [sp_on_loop-16, sp_on_loop-8) vs saved xR [sp_on_loop, sp_on_loop+8)
            z3.UGT(sp_on_loop - 8, sp_on_loop),
        ))
        self.assertEqual(s.check(), z3.unsat, 'loop stub SP balance / alignment / non-overlap failed')

        # Prove LDR_POST(R, 31, 16) encoding matches Arm ARM C6.2.159 LDR (immediate) Post-index 64-bit
        r = z3.BitVec('r', 5)
        w = z3.BitVecVal(0xF8400400 | (16 << 12) | (31 << 5), 32) | z3.ZeroExt(27, r)
        s2 = z3.Solver()
        s2.add(r != 31, z3.Or(
            z3.Extract(31, 30, w) != z3.BitVecVal(0b11, 2),   # size=64-bit
            z3.Extract(29, 27, w) != z3.BitVecVal(0b111, 3),
            z3.Extract(26, 26, w) != z3.BitVecVal(0, 1),      # V=0
            z3.Extract(25, 24, w) != z3.BitVecVal(0, 2),
            z3.Extract(23, 22, w) != z3.BitVecVal(0b01, 2),   # opc=LDR
            z3.Extract(20, 12, w) != z3.BitVecVal(16, 9),     # imm9=+16
            z3.Extract(11, 10, w) != z3.BitVecVal(0b01, 2),   # post-index
            z3.Extract(9, 5, w) != z3.BitVecVal(31, 5),       # Rn=sp
            z3.Extract(4, 0, w) != r,                         # Rt=R
        ))
        self.assertEqual(s2.check(), z3.unsat, 'LDR_POST encoding mismatch')


# ---- Soundness & Negative Refusal Tests ----
class SoundnessTests(unittest.TestCase):
    def _build_img(self, words, at=0x200, table=None, tab_at=0x1000, size=0x2000):
        img = bytearray(size)
        struct.pack_into(f'<{len(words)}I', img, at, *words)
        if table is not None:
            img[tab_at:tab_at + len(table)] = table
        return img

    def test_switch_refuses_unguarded_clobbered_and_bypassed(self):
        at = 0x200
        tab_at = 0x1000
        # Valid 2-case ldrb switch: case 0 -> +0x24, case 1 -> +0x28
        table = bytes([0, 1])

        # 1. Unguarded (no cmp + b.hi or and mask) -> refused
        w_unguarded = [
            ADRP(13, at, tab_at),
            ADDI(13, 13, tab_at & 0xFFF),
            adr(2, at + 8, at + 0x18),
            ldrb_reg(3, 13, 0),
            add_x_lsl2(2, 2, 3),
            br_reg(2),
            add_w_imm(18, 18, 1),
            RET,
        ]
        img = self._build_img(w_unguarded, at, table, tab_at)
        insl = list(MD.disasm(bytes(img[at:at + 4 * len(w_unguarded)]), at))
        self.assertEqual(xr.resolve_adr_switches(img, insl, at, at + 4 * len(w_unguarded)), {})

        # 2. Index clobbered between cmp+b.hi and ldrb -> refused
        w_clobber_idx = [
            ADRP(13, at, tab_at),
            ADDI(13, 13, tab_at & 0xFFF),
            cmp_w_imm(0, 1),
            b_cond(8, at + 12, at + 0x28),   # b.hi out
            add_w_imm(0, 0, 1),              # clobbers w0!
            adr(2, at + 20, at + 0x24),
            ldrb_reg(3, 13, 0),
            add_x_lsl2(2, 2, 3),
            br_reg(2),
            add_w_imm(18, 18, 1),
            RET,
        ]
        img2 = self._build_img(w_clobber_idx, at, table, tab_at)
        insl2 = list(MD.disasm(bytes(img2[at:at + 4 * len(w_clobber_idx)]), at))
        self.assertEqual(xr.resolve_adr_switches(img2, insl2, at, at + 4 * len(w_clobber_idx)), {})

        # 3. Branch bypassing guard (lands on adr after b.hi) -> refused
        w_bypass = [
            ADRP(13, at, tab_at),
            ADDI(13, 13, tab_at & 0xFFF),
            cbz_w(1, at + 8, at + 0x18),     # bypasses cmp+b.hi straight to adr!
            cmp_w_imm(0, 1),
            b_cond(8, at + 16, at + 0x2c),
            NOP,
            adr(2, at + 24, at + 0x28),
            ldrb_reg(3, 13, 0),
            add_x_lsl2(2, 2, 3),
            br_reg(2),
            add_w_imm(18, 18, 1),
            RET,
        ]
        img3 = self._build_img(w_bypass, at, table, tab_at)
        insl3 = list(MD.disasm(bytes(img3[at:at + 4 * len(w_bypass)]), at))
        self.assertEqual(xr.resolve_adr_switches(img3, insl3, at, at + 4 * len(w_bypass)), {})

        # 4. Call clobbers caller-saved table base x13 -> refused
        w_call_clobber = [
            ADRP(13, at, tab_at),
            ADDI(13, 13, tab_at & 0xFFF),
            BL(at + 8, 0x800),               # clobbers x13!
            cmp_w_imm(0, 1),
            b_cond(8, at + 16, at + 0x28),
            adr(2, at + 20, at + 0x24),
            ldrb_reg(3, 13, 0),
            add_x_lsl2(2, 2, 3),
            br_reg(2),
            add_w_imm(18, 18, 1),
            RET,
        ]
        img4 = self._build_img(w_call_clobber, at, table, tab_at)
        insl4 = list(MD.disasm(bytes(img4[at:at + 4 * len(w_call_clobber)]), at))
        self.assertEqual(xr.resolve_adr_switches(img4, insl4, at, at + 4 * len(w_call_clobber)), {})

        # 5. Out-of-region table entry -> refused
        bad_table = bytes([0, 99])
        w_oob = [
            ADRP(13, at, tab_at),
            ADDI(13, 13, tab_at & 0xFFF),
            cmp_w_imm(0, 1),
            b_cond(8, at + 12, at + 0x24),
            adr(2, at + 16, at + 0x20),
            ldrb_reg(3, 13, 0),
            add_x_lsl2(2, 2, 3),
            br_reg(2),
            add_w_imm(18, 18, 1),
            RET,
        ]
        img5 = self._build_img(w_oob, at, bad_table, tab_at)
        insl5 = list(MD.disasm(bytes(img5[at:at + 4 * len(w_oob)]), at))
        self.assertEqual(xr.resolve_adr_switches(img5, insl5, at, at + 4 * len(w_oob)), {})

    def test_plan_loop_refusals(self):
        at = 0x200
        # Multi-entry (external inbound ref strictly inside (lo, hi))
        w_basic = [ADDI(18, 18, 1), sub_w_imm(0, 0, 1), cbnz_w(0, at + 8, at)]
        img = self._build_img(w_basic, at)
        with self.assertRaisesRegex(xr.Refuse, 'external ref'):
            xr.plan_loop(img, at, at + 12, inbound_refs=[(0x800, at + 4)])
        # Call inside loop
        w_call = [ADDI(18, 18, 1), BL(at + 4, 0x800), cbnz_w(0, at + 8, at)]
        with self.assertRaisesRegex(xr.Refuse, 'call'):
            xr.plan_loop(self._build_img(w_call, at), at, at + 12)
        # Return inside loop
        w_ret = [ADDI(18, 18, 1), RET, cbnz_w(0, at + 8, at)]
        with self.assertRaisesRegex(xr.Refuse, 'return'):
            xr.plan_loop(self._build_img(w_ret, at), at, at + 12)
        # SP modification inside loop
        w_sp = [ADDI(18, 18, 1), SUBI(31, 31, 16), ADDI(31, 31, 16), cbnz_w(0, at + 12, at)]
        with self.assertRaisesRegex(xr.Refuse, 'sp modified'):
            xr.plan_loop(self._build_img(w_sp, at), at, at + 16)
        # Register offset from sp: ldr x0, [sp, x1]
        w_sp_reg = [ADDI(18, 18, 1), 0xF8616BE0, cbnz_w(0, at + 8, at)]
        with self.assertRaisesRegex(xr.Refuse, 'register offset from sp'):
            xr.plan_loop(self._build_img(w_sp_reg, at), at, at + 12)
        # Out-of-range +16 pair offset: ldp q0, q1, [sp, #0x3f0] (0x3f0 + 0x10 = 0x400 > 0x3f0)
        ldp_q_max = 0xAD4007E0 | (63 << 15)  # ldp q0, q1, [sp, #0x3f0]
        w_pair_oob = [ADDI(18, 18, 1), ldp_q_max, cbnz_w(0, at + 8, at)]
        with self.assertRaisesRegex(xr.Refuse, 'sp-shift pair offset'):
            xr.plan_loop(self._build_img(w_pair_oob, at), at, at + 12)
        # Unproved br inside loop
        w_br = [ADDI(18, 18, 1), br_reg(2), cbnz_w(0, at + 8, at)]
        with self.assertRaisesRegex(xr.Refuse, 'unproved indirect branch'):
            xr.plan_loop(self._build_img(w_br, at), at, at + 12)
        # Below-sp red-zone access inside loop -> refused
        w_redzone = [ADDI(18, 18, 1), 0xF85F83E0, cbnz_w(0, at + 8, at)]  # ldur x0, [sp, #-8]
        with self.assertRaisesRegex(xr.Refuse, 'below sp'):
            xr.plan_loop(self._build_img(w_redzone, at), at, at + 12)
        # Back-edge directly to L_lo is ALLOWED and succeeds!
        p = xr.plan_loop(img, at, at + 12)
        self.assertEqual(p['R'], 19)
        self.assertTrue(p['fallthrough'])
        self.assertTrue(p['fallthrough_dirty'])

    def test_early_epilogue_and_below_sp_refusals(self):
        """Regression for Luigi's Mansion 3 main+0x81d220 / 0xd6bf10 and BotW 0x1700e4:
        Clang AArch64 shrink-wrapping can restore sp (mov sp, x29 or add sp, sp, #N) before a leaf loop
        that still reads/writes VLA or local stack arrays below sp."""
        at = 0x200
        MOV_FP_SP = 0x910003FD      # mov x29, sp
        MOV_SP_FP = 0x910003BF      # mov sp, x29
        MOV_X12_SP = 0x910003EC     # mov x12, sp
        SUB_X12_X12_X1 = 0xCB01018C # sub x12, x12, x1
        MOV_SP_X12 = 0x9100019F     # mov sp, x12
        MOV_X20_SP = 0x910003F4     # mov x20, sp
        MOV_SP_X20 = 0x9100029F     # mov sp, x20

        # 1. VLA + early epilogue (LM3 main+0x81d220 shape): mov sp, x29; ldp x29, x30, [sp], #16 before loop -> refused
        w_vla_early = [
            STP_PRE(29, 30, 31, -16),
            MOV_FP_SP,
            MOV_X12_SP,
            SUB_X12_X12_X1,
            MOV_SP_X12,
            MOV_SP_FP,
            LDP_POST(29, 30, 31, 16),
            ADDI(18, 18, 1),                # loop header at at+0x1c
            sub_w_imm(0, 0, 1),
            cbnz_w(0, at + 0x24, at + 0x1C),
            RET,
        ]
        img1 = self._build_img(w_vla_early, at)
        self.assertEqual(xr.find_loop_regions(img1, at, at + 4 * len(w_vla_early), min_sites=1), [])

        # 2. Fixed-frame early epilogue (LM3 0xd6bf10 / BotW 0x1700e4 shape): add sp, sp, #0x400 before loop -> refused
        w_fixed_early = [
            SUBI(31, 31, 0x400),
            MOV_X12_SP,
            ADDI(31, 31, 0x400),
            ADDI(18, 18, 1),                # loop header at at+0xc
            sub_w_imm(0, 0, 1),
            cbnz_w(0, at + 0x14, at + 0x0C),
            RET,
        ]
        img2 = self._build_img(w_fixed_early, at)
        self.assertEqual(xr.find_loop_regions(img2, at, at + 4 * len(w_fixed_early), min_sites=1), [])

        # 3. Non-alloca dynamic sp restore (llvm.stackrestore mov sp, x20) before loop -> refused
        w_stackrestore = [
            MOV_X20_SP,
            MOV_X12_SP,
            SUB_X12_X12_X1,
            MOV_SP_X12,
            MOV_SP_X20,
            ADDI(18, 18, 1),                # loop header at at+0x14
            sub_w_imm(0, 0, 1),
            cbnz_w(0, at + 0x1C, at + 0x14),
            RET,
        ]
        img3 = self._build_img(w_stackrestore, at)
        self.assertEqual(xr.find_loop_regions(img3, at, at + 4 * len(w_stackrestore), min_sites=1), [])

        # 4. Normal VLA function where mov sp, x29 is ONLY in the epilogue AFTER the loop -> STILL ACCEPTED
        w_vla_normal = [
            STP_PRE(29, 30, 31, -16),
            MOV_FP_SP,
            MOV_X12_SP,
            SUB_X12_X12_X1,
            MOV_SP_X12,
            ADDI(18, 18, 1),                # loop header at at+0x14 (sp is below VLA!)
            sub_w_imm(0, 0, 1),
            cbnz_w(0, at + 0x1C, at + 0x14),
            MOV_SP_FP,
            LDP_POST(29, 30, 31, 16),
            RET,
        ]
        img4 = self._build_img(w_vla_normal, at)
        lps4 = xr.find_loop_regions(img4, at, at + 4 * len(w_vla_normal), min_sites=1)
        self.assertEqual(len(lps4), 1)
        self.assertEqual(lps4[0]['start'], at + 0x14)

        # 5. Tail-recursive function (Bayonetta 3 0x7d0d3c shape): add sp; b fn_start opens a fresh frame -> STILL ACCEPTED
        w_tailrec = [
            SUBI(31, 31, 0x40),
            ADDI(18, 18, 1),                # loop header at at+0x4
            sub_w_imm(0, 0, 1),
            cbnz_w(0, at + 0x0C, at + 0x04),
            ADDI(31, 31, 0x40),
            B(at + 0x14, at),               # tail-recursive branch to fn_start
        ]
        img5 = self._build_img(w_tailrec, at)
        lps5 = xr.find_loop_regions(img5, at, at + 4 * len(w_tailrec), min_sites=1)
        self.assertEqual(len(lps5), 1)
        self.assertEqual(lps5[0]['start'], at + 0x04)

        # 6. Whole-function plan() refuses access through a stack-derived register after sp is popped above it
        w_whole_freed = [
            SUBI(31, 31, 0x40),
            MOV_X12_SP,
            ADDI(18, 18, 1),
            ADDI(31, 31, 0x40),
            LDRX(0, 12, 6),                 # ldr x0, [x12, #0x30] -> [entry_sp - 0x10] < current sp!
            RET,
        ]
        img6 = self._build_img(w_whole_freed, at)
        with self.assertRaisesRegex(xr.Refuse, 'below current sp'):
            xr.plan(img6, at, at + 4 * len(w_whole_freed))

        # 7. Whole-function plan() refuses direct below-sp access (ldur x0, [sp, #-8])
        w_whole_redzone = [
            ADDI(18, 18, 1),
            0xF85F83E0,                     # ldur x0, [sp, #-8]
            RET,
        ]
        img7 = self._build_img(w_whole_redzone, at)
        with self.assertRaisesRegex(xr.Refuse, 'below sp'):
            xr.plan(img7, at, at + 4 * len(w_whole_redzone))


# ---- Unicorn 2.1.4 Live ARM64 Execution Verification (>= 1,600 trials) ----
@unittest.skipIf(uc is None, 'optional ARM64 execution dependency: unicorn')
class UnicornW13Proofs(unittest.TestCase):
    CODE_BASE = 0x00000000
    PATCH_BASE = 0x00040000
    KEY_PAGE = 0x00300000
    STATE_PAGE = 0x00304000
    TSD_PAGE = 0x00400000
    STACK_BASE = 0x00500000
    DATA_BASE = 0x00600000
    SENTINEL_LR = 0x0000FFC0
    SLOT = {'K18': 0x40, 'KTLS': 0x48, 'KTLR': 0x50, 'KGATE': 0x58}
    KEY_INDEX = {'K18': 0, 'KTLS': 1, 'KTLR': 2, 'KGATE': 3}

    def _exec_compare_fn(self, img_bytes, fn_start, fn_end, trials, rng, init_fn, plan_kw=None, adr_regs=()):
        """Compare oracle vs x18_rename.plan()+build() copy across `trials` randomized runs."""
        assert uc is not None and arm is not None
        p = xr.plan(img_bytes, fn_start, fn_end, **(plan_kw or {}))
        out_words, _, off = xr.build(
            p, self.PATCH_BASE, self.KEY_PAGE, self.KEY_INDEX['K18'], self.STATE_PAGE,
            ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR'],
        )
        first_w = struct.unpack_from('<I', img_bytes, fn_start)[0]
        rel = xr.relocate_entry(first_w, fn_start, self.PATCH_BASE + 4 * off)
        self.assertIsNotNone(rel)
        assert rel is not None
        out_words[off] = rel
        patch_bytes = struct.pack(f'<{len(out_words)}I', *out_words)
        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()
        copy_base = self.PATCH_BASE + 4 * xr.STUB_WORDS

        for _ in range(trials):
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[30] = self.SENTINEL_LR
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28
            data_buf = bytearray(rng.randbytes(0x1000))
            init_fn(init_gprs, data_buf, self.DATA_BASE, rng)
            init_k18 = init_gprs[18]

            def run_one(mode, data_buf=data_buf, init_gprs=init_gprs, init_vecs=init_vecs,
                        init_nzcv=init_nzcv, init_k18=init_k18):
                assert uc is not None and arm is not None
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                mu.mem_map(self.CODE_BASE, 0x20000)
                mu.mem_map(self.PATCH_BASE, 0x40000)
                mu.mem_map(self.KEY_PAGE, 0x10000)
                mu.mem_map(self.TSD_PAGE, 0x10000)
                mu.mem_map(self.STACK_BASE, 0x20000)
                mu.mem_map(self.DATA_BASE, 0x10000)
                mu.mem_write(self.CODE_BASE, bytes(img_bytes))
                mu.mem_write(self.PATCH_BASE, patch_bytes)
                mu.mem_write(self.DATA_BASE, bytes(data_buf))
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(self.KEY_PAGE + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                mu.mem_write(self.TSD_PAGE + self.SLOT['K18'], struct.pack('<Q', init_k18))
                mu.mem_write(self.STATE_PAGE + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, self.TSD_PAGE)
                mu.reg_write(arm.UC_ARM64_REG_SP, self.STACK_BASE + 0x18000)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

                if mode == 'oracle':
                    mu.emu_start(self.CODE_BASE + fn_start, self.SENTINEL_LR, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])
                else:
                    brk_fill = struct.pack('<I', 0xD4200020) * ((fn_end - fn_start) // 4)
                    mu.mem_write(self.CODE_BASE + fn_start, brk_fill)
                    mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                    mu.emu_start(self.PATCH_BASE, self.SENTINEL_LR, count=200000)
                    k18_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['K18'], 8)))[0]

                res_gprs = {}
                for r in range(31):
                    if r in (16, 17, 18):
                        continue
                    v = mu.reg_read(gpr_ids[r])
                    if mode == 'copy' and r in adr_regs and copy_base <= v < copy_base + (fn_end - fn_start):
                        v = fn_start + (v - copy_base)
                    res_gprs[r] = v
                res_vecs = [_read_vec(mu, vid) for vid in vec_ids]
                res_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000
                res_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
                mem_out = bytes(mu.mem_read(self.DATA_BASE, 0x1000))
                return res_gprs, res_vecs, res_nzcv, res_sp, k18_end, mem_out

            self.assertEqual(run_one('oracle'), run_one('copy'))
        return p

    def test_suite_a_adr_switches_whole_fn_300_trials(self):
        """Suite A (300 trials): adr-anchored ldrb, ldrh, ldrsw switches (hoisted adrp+add,
        mov index copy, b.hi/b.hs/b.ls and bitmask guards) in whole-function x18_rename."""
        rng = random.Random(20261301)

        # A1: ldrb + hoisted adrp+add + mov index copy + b.hi + loop (100 trials)
        at = 0x200
        tab_b = 0x1000
        # Function: x13 = &tab_b; loop w0 times: idx = (w18 & 3); mov w4, w5; cmp w4, #3; b.hi done;
        # adr x2, L; ldrb w3, [x13, x4]; add x2, x2, x3, lsl #2; br x2; 4 cases mutating x18 & x1
        w = [
            ADRP(13, at, tab_b),                            # 0x200
            ADDI(13, 13, tab_b & 0xFFF),                    # 0x204
            # loop header 0x208:
            cbz_w(0, at + 0x08, at + 0x54),                 # 0x208: if w0 == 0 goto done
            sub_w_imm(0, 0, 1),                             # 0x20c
            and_w_imm(5, 18, 0, 2),                         # 0x210: w5 = w18 & 7
            mov_w(4, 5),                                    # 0x214: mov w4, w5
            cmp_w_imm(4, 3),                                # 0x218: cmp w4, #3
            b_cond(8, at + 0x1c, at + 0x50),                # 0x21c: b.hi default
            adr(2, at + 0x20, at + 0x30),                   # 0x220: adr x2, L(0x230)
            ldrb_reg(3, 13, 4),                             # 0x224: ldrb w3, [x13, x4]
            add_x_lsl2(2, 2, 3),                            # 0x228: add x2, x2, x3, lsl #2
            br_reg(2),                                      # 0x22c: br x2
            # 0x230: case 0 (off 0)
            ADDI(18, 18, 3),                                # 0x230
            B(at + 0x34, at + 0x08),                        # 0x234
            # 0x238: case 1 (off 2)
            ADDI(18, 18, 5),                                # 0x238
            B(at + 0x3c, at + 0x08),                        # 0x23c
            # 0x240: case 2 (off 4)
            ADDI(18, 18, 11),                               # 0x240
            B(at + 0x44, at + 0x08),                        # 0x244
            # 0x248: case 3 (off 6)
            ADDI(18, 18, 17),                               # 0x248
            B(at + 0x4c, at + 0x08),                        # 0x24c
            # 0x250: default
            ADDI(18, 18, 1),                                # 0x250
            # 0x254: done
            MOVX(0, 18),                                    # 0x254
            RET,                                            # 0x258
        ]
        img = bytearray(0x2000)
        struct.pack_into(f'<{len(w)}I', img, at, *w)
        img[tab_b:tab_b + 4] = bytes([0, 2, 4, 6])
        p1 = self._exec_compare_fn(
            img, at, at + 4 * len(w), 100, rng,
            lambda g, d, b, r: g.update({0: r.randint(0, 12), 18: r.randint(0, 1000)}),
            adr_regs=(2,),
        )
        self.assertEqual(p1['br_in'], 1)

        # A2: ldrh + b.hs + hoisted base (100 trials)
        tab_h = 0x1100
        w2 = [
            ADRP(14, at, tab_h),                            # 0x200
            ADDI(14, 14, tab_h & 0xFFF),                    # 0x204
            cmp_w_imm(0, 4),                                # 0x208: cmp w0, #4
            b_cond(2, at + 0x0c, at + 0x40),                # 0x20c: b.hs default (count=4)
            adr(2, at + 0x10, at + 0x20),                   # 0x210: adr x2, 0x220
            ldrh_lsl1(3, 14, 0),                            # 0x214: ldrh w3, [x14, x0, lsl #1]
            add_x_lsl2(2, 2, 3),                            # 0x218
            br_reg(2),                                      # 0x21c
            ADDI(18, 18, 7), B(at + 0x24, at + 0x44),       # 0x220: case 0
            ADDI(18, 18, 13), B(at + 0x2c, at + 0x44),      # 0x228: case 1
            ADDI(18, 18, 19), B(at + 0x34, at + 0x44),      # 0x230: case 2
            ADDI(18, 18, 23), B(at + 0x3c, at + 0x44),      # 0x238: case 3
            ADDI(18, 18, 29),                               # 0x240: default
            MOVX(0, 18),                                    # 0x244
            RET,                                            # 0x248
        ]
        img2 = bytearray(0x2000)
        struct.pack_into(f'<{len(w2)}I', img2, at, *w2)
        struct.pack_into('<4H', img2, tab_h, 0, 2, 4, 6)
        p2 = self._exec_compare_fn(
            img2, at, at + 4 * len(w2), 100, rng,
            lambda g, d, b, r: g.update({0: r.randint(0, 6)}),
            adr_regs=(2,),
        )
        self.assertEqual(p2['br_in'], 1)

        # A3: ldrsw (signed negative & positive offsets) + and-mask guard (100 trials)
        tab_s = 0x1200
        w3 = [
            B(at, at + 0x14),                               # 0x200: skip case 0 before L
            ADDI(18, 18, 101),                              # 0x204: case 0 (L - 16)
            B(at + 0x08, at + 0x40),                        # 0x208
            ADDI(18, 18, 202),                              # 0x20c: case 1 (L - 8)
            B(at + 0x10, at + 0x40),                        # 0x210
            # 0x214: dispatch with and mask #3
            ADRP(15, at + 0x14, tab_s),                     # 0x214
            ADDI(15, 15, tab_s & 0xFFF),                    # 0x218
            and_w_imm(1, 0, 0, 1),                          # 0x21c: and w1, w0, #3 (imms=1 -> mask 3)
            adr(2, at + 0x20, at + 0x30),                   # 0x220: adr x2, L(0x230)
            ldrsw_lsl2(3, 15, 1),                           # 0x224: ldrsw x3, [x15, x1, lsl #2]
            add_x_reg(2, 2, 3),                             # 0x228: add x2, x2, x3 (scale=1)
            br_reg(2),                                      # 0x22c
            # 0x230: L, case 2 (0)
            ADDI(18, 18, 303),                              # 0x230
            B(at + 0x34, at + 0x40),                        # 0x234
            # 0x238: case 3 (+8)
            ADDI(18, 18, 404),                              # 0x238
            NOP,                                            # 0x23c
            MOVX(0, 18),                                    # 0x240
            RET,                                            # 0x244
        ]
        img3 = bytearray(0x2000)
        struct.pack_into(f'<{len(w3)}I', img3, at, *w3)
        struct.pack_into('<4i', img3, tab_s, -44, -36, 0, 8)
        p3 = self._exec_compare_fn(
            img3, at, at + 4 * len(w3), 100, rng,
            lambda g, d, b, r: g.update({0: r.randint(0, 100)}),
            adr_regs=(2,),
        )
        self.assertEqual(p3['br_in'], 1)

    def _exec_compare_loop(self, img_bytes, fn_start, loop_lo, loop_hi, stop_pc, trials, rng, init_fn,
                           switches=None, fp_delta=None, allow_tpidr=True, check_off_path=True):
        """Compare oracle vs plan_loop()+build_loop() copy across `trials` randomized runs,
        verifying bit-exact GPRs (INCLUDING x16, x17!), v0..v31, NZCV, SP, K18, and data memory."""
        assert uc is not None and arm is not None
        p = xr.plan_loop(
            img_bytes, loop_lo, loop_hi, switches=switches, allow_tpidr=allow_tpidr, fp_delta=fp_delta,
        )
        out_words, _, off = xr.build_loop(
            p, self.PATCH_BASE, self.KEY_PAGE, self.KEY_INDEX['K18'], self.STATE_PAGE,
            ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR'],
        )
        first_w = struct.unpack_from('<I', img_bytes, loop_lo)[0]
        rel = xr.relocate_entry(first_w, loop_lo, self.PATCH_BASE + 4 * off)
        self.assertIsNotNone(rel)
        assert rel is not None
        out_words[off] = rel
        patch_bytes = struct.pack(f'<{len(out_words)}I', *out_words)
        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()

        orig_tpidr = {}
        for a in range(loop_lo, loop_hi, 4):
            w = struct.unpack_from('<I', img_bytes, a)[0]
            tk, rt = xr.tpidr_read(w)
            if tk is not None:
                orig_tpidr[self.CODE_BASE + a] = (tk, rt)

        modes = ('oracle', 'copy', 'off') if check_off_path else ('oracle', 'copy')
        for trial in range(trials):
            init_gprs = {r: rng.getrandbits(64) for r in range(31)}
            init_gprs[30] = self.SENTINEL_LR
            init_vecs = [rng.getrandbits(128) for _ in range(32)]
            init_nzcv = rng.randint(0, 15) << 28
            init_k18 = rng.getrandbits(64)
            init_ktls = rng.getrandbits(64)
            init_ktlr = rng.getrandbits(64)
            init_gprs[18] = init_k18
            data_buf = bytearray(rng.randbytes(0x2000))
            stack_buf = bytearray(rng.randbytes(0x400))
            sp0 = self.STACK_BASE + 0x18000
            init_fn(init_gprs, data_buf, stack_buf, self.DATA_BASE, sp0, rng)

            results = {}
            for mode in modes:
                if mode == 'off' and trial % 4 != 0:
                    continue
                mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                mu.mem_map(self.CODE_BASE, 0x20000)
                mu.mem_map(self.PATCH_BASE, 0x40000)
                mu.mem_map(self.KEY_PAGE, 0x10000)
                mu.mem_map(self.TSD_PAGE, 0x10000)
                mu.mem_map(self.STACK_BASE, 0x20000)
                mu.mem_map(self.DATA_BASE, 0x10000)
                mu.mem_write(self.CODE_BASE, bytes(img_bytes))
                mu.mem_write(self.PATCH_BASE, patch_bytes)
                mu.mem_write(self.DATA_BASE, bytes(data_buf))
                mu.mem_write(sp0, bytes(stack_buf))
                for k, idx in self.KEY_INDEX.items():
                    mu.mem_write(self.KEY_PAGE + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                mu.mem_write(self.TSD_PAGE + self.SLOT['K18'], struct.pack('<Q', init_k18))
                mu.mem_write(self.TSD_PAGE + self.SLOT['KTLS'], struct.pack('<Q', init_ktls))
                mu.mem_write(self.TSD_PAGE + self.SLOT['KTLR'], struct.pack('<Q', init_ktlr))
                mu.mem_write(self.STATE_PAGE + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))
                mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, self.TSD_PAGE)
                mu.reg_write(arm.UC_ARM64_REG_TPIDR_EL0, init_ktls)
                mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
                for r, val in init_gprs.items():
                    mu.reg_write(gpr_ids[r], val)
                for i, v in enumerate(init_vecs):
                    _write_vec(mu, vec_ids[i], v)
                mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

                if mode == 'oracle':
                    if orig_tpidr:
                        def hook_tpidr(uc_inst, address, size, user_data, init_ktls=init_ktls, init_ktlr=init_ktlr):
                            assert arm is not None
                            info = orig_tpidr.get(address)
                            if info is not None:
                                tk, rt = info
                                val = init_ktls if tk == 'tpidr_r' else init_ktlr
                                if rt != 31:
                                    uc_inst.reg_write(gpr_ids[rt], val)
                                uc_inst.reg_write(arm.UC_ARM64_REG_PC, address + 4)
                        mu.hook_add(uc.UC_HOOK_CODE, hook_tpidr, begin=self.CODE_BASE + loop_lo, end=self.CODE_BASE + loop_hi)
                    mu.emu_start(self.CODE_BASE + fn_start, self.CODE_BASE + stop_pc, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])
                elif mode == 'copy':
                    # Branch at loop_lo -> PATCH_BASE, poison rest of loop body with BRK, poison hw x18
                    mu.mem_write(self.CODE_BASE + loop_lo, struct.pack('<I', B(loop_lo, self.PATCH_BASE)))
                    if loop_hi > loop_lo + 4:
                        brk_fill = struct.pack('<I', 0xD4200020) * ((loop_hi - loop_lo - 4) // 4)
                        mu.mem_write(self.CODE_BASE + loop_lo + 4, brk_fill)
                    mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                    mu.emu_start(self.CODE_BASE + fn_start, self.CODE_BASE + stop_pc, count=200000)
                    k18_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['K18'], 8)))[0]
                else:
                    # Off-path: branch at loop_lo -> PATCH_BASE with DM_X18_RENAME=0; runs original body
                    if orig_tpidr:
                        def hook_tpidr2(uc_inst, address, size, user_data, init_ktls=init_ktls, init_ktlr=init_ktlr):
                            assert arm is not None
                            info = orig_tpidr.get(address)
                            if info is not None:
                                tk, rt = info
                                val = init_ktls if tk == 'tpidr_r' else init_ktlr
                                if rt != 31:
                                    uc_inst.reg_write(gpr_ids[rt], val)
                                uc_inst.reg_write(arm.UC_ARM64_REG_PC, address + 4)
                        mu.hook_add(uc.UC_HOOK_CODE, hook_tpidr2, begin=self.CODE_BASE + loop_lo, end=self.CODE_BASE + loop_hi)
                    mu.mem_write(self.CODE_BASE + loop_lo, struct.pack('<I', B(loop_lo, self.PATCH_BASE)))
                    mu.emu_start(self.CODE_BASE + fn_start, self.CODE_BASE + stop_pc, count=200000)
                    k18_end = mu.reg_read(gpr_ids[18])

                # Check EVERY GPR except x18 (including x16 and x17!)
                res_gprs = {r: mu.reg_read(gpr_ids[r]) for r in range(31) if r != 18}
                res_vecs = [_read_vec(mu, vid) for vid in vec_ids]
                res_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000
                res_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
                mem_out = bytes(mu.mem_read(self.DATA_BASE, 0x2000))
                stk_out = bytes(mu.mem_read(sp0, 0x400))
                results[mode] = (res_gprs, res_vecs, res_nzcv, res_sp, k18_end, mem_out, stk_out)

            self.assertEqual(results['oracle'], results['copy'])
            if 'off' in results:
                self.assertEqual(results['oracle'], results['off'])
        return p

    def test_suite_b_loop_regions_500_trials(self):
        """Suite B (500 trials): live x16/x17/NZCV across entry & exits, clean & dirty exits,
        back-edge to L_lo, +16 [sp] shifts (all forms) + combined ldr/str x18, [sp, #off],
        tpidr_el0/tpidrro_el0 inside loops, and fixed-FP x29 scavenging."""
        rng = random.Random(20261302)

        # B1 (250 trials): live NZCV checked at entry (b.eq clean exit!), live x16/x17 preserved across
        # entry and exits, +16 sp shifts (ldr, str, ldur, stur, ldp, stp, add, mov), combined
        # ldr x18, [sp, #0x50] & str x18, [sp, #0x58], tpidr_el0, back-edge to L_lo, fall-through exit
        at = 0x200
        # Pre-loop at 0x200 sets flags via cmp w1, #0, then falls through to L_lo=0x204!
        w1 = [
            0x7100003F,                                     # 0x200: cmp w1, #0 (live NZCV into loop!)
            # --- loop [0x204, 0x250) ---
            b_cond(0, at + 0x04, at + 0x54),                # 0x204: b.eq early_clean_exit (uses entry NZCV!)
            LDRX(18, 31, 0x50 // 8),                        # 0x208: ldr x18, [sp, #0x50] (combined x18+sp!)
            xr.LDUR(4, 31, 0x60),                           # 0x20c: ldur x4, [sp, #0x60]
            add_x_reg(18, 18, 4),                           # 0x210: add x18, x18, x4
            add_x_reg(18, 18, 16),                          # 0x214: add x18, x18, x16 (live x16!)
            add_x_reg(18, 18, 17),                          # 0x218: add x18, x18, x17 (live x17!)
            LDP(5, 6, 31, 0x70),                            # 0x21c: ldp x5, x6, [sp, #0x70]
            add_x_reg(18, 18, 5),                           # 0x220
            STP(18, 6, 31, 0x80),                           # 0x224: stp x18, x6, [sp, #0x80] (combined x18+sp pair!)
            ADDI(7, 31, 0x40),                              # 0x228: add x7, sp, #0x40
            0x910003E8,                                     # 0x22c: mov x8, sp
            xr.MRS_TPIDR_EL0 | 9,                           # 0x230: mrs x9, tpidr_el0
            add_x_reg(18, 18, 9),                           # 0x234: add x18, x18, x9
            STRX(18, 31, 0x50 // 8),                        # 0x238: str x18, [sp, #0x50]
            xr.STUR(18, 31, 0x68),                          # 0x23c: stur x18, [sp, #0x68]
            sub_w_imm(1, 1, 1),                             # 0x240: sub w1, w1, #1
            0x7100003F,                                     # 0x244: cmp w1, #0 (sets NZCV for next iter / exit)
            b_cond(1, at + 0x48, at + 0x04),                # 0x248: b.ne L_lo (0x204)!
            # 0x24c: fall-through exit (with live NZCV Z=1!)
            NOP,                                            # 0x24c
            # --- post-loop at 0x250 ---
            0xD53B420A,                                     # 0x250: mrs x10, nzcv (check live NZCV after fallthrough!)
            # 0x254: early_clean_exit
            0xD53B420B,                                     # 0x254: mrs x11, nzcv (check live NZCV after clean exit!)
            add_x_reg(0, 16, 17),                           # 0x258: x0 = x16 + x17 (verify live x16/x17!)
            NOP,                                            # 0x25c: stop_pc
        ]
        img1 = bytearray(0x2000)
        struct.pack_into(f'<{len(w1)}I', img1, at, *w1)
        p1 = self._exec_compare_loop(
            img1, at, at + 0x04, at + 0x50, at + 0x5c, 250, rng,
            lambda g, d, s, db, sp0, r: g.update({1: r.randint(0, 6)}),
        )
        self.assertEqual(p1['sp_rewrites'], 8)
        self.assertEqual(p1['tpidr'], 1)
        self.assertTrue(p1['fallthrough'])

        # B2 (250 trials): fixed-FP x29 scavenging inside a loop where ALL 27 GPRs are used
        # (modeling BaseProcExecutor 0x69147c..0x691be0!)
        use_all = [add_x_reg(0, 0, r) for r in range(1, 16)] + [add_x_reg(0, 0, r) for r in range(19, 29)]
        # Loop starts at at, uses x0..x15, x19..x28, reads [x29, #-0x30] into x18 and [sp, #0x50] into x18
        loop_words = [
            0xF85D03B2,                                     # ldur x18, [x29, #-0x30]
            LDRX(1, 31, 0x50 // 8),                         # ldr x1, [sp, #0x50]
            add_x_reg(18, 18, 1),                           # add x18, x18, x1
            0xD100A3AE,                                     # sub x14, x29, #0x28
            LDRX(2, 14, 0),                                 # ldr x2, [x14]
            add_x_reg(18, 18, 2),                           # add x18, x18, x2
            xr.MRS_TPIDRRO_EL0 | 18,                        # mrs x18, tpidrro_el0
            add_x_reg(18, 18, 1),                           # add x18, x18, x1
            STRX(18, 31, 0x50 // 8),                        # str x18, [sp, #0x50]
        ] + use_all + [
            sub_w_imm(15, 15, 1),
            cbnz_w(15, at + 4 * (9 + len(use_all) + 1), at),
        ]
        stop_off = at + 4 * len(loop_words)
        w2 = loop_words + [NOP]
        img2 = bytearray(0x2000)
        struct.pack_into(f'<{len(w2)}I', img2, at, *w2)
        fp_delta = 0xB0

        def init_b2(g, d, s, db, sp0, r):
            g[29] = sp0 + fp_delta
            g[15] = r.randint(1, 4)

        p2 = self._exec_compare_loop(
            img2, at, at, stop_off, stop_off, 250, rng, init_b2, fp_delta=fp_delta,
        )
        self.assertEqual(p2['R'], 29)
        self.assertTrue(p2['x29_scavenged'])
        self.assertEqual(p2['fp_rewrites'], 2)
        self.assertEqual(p2['sp_rewrites'], 2)

    def test_suite_c_patch_nso_auto_discovery_200_trials(self):
        """Suite C (200 trials): end-to-end patch_nso.py build-ID-free DM_X18_AUTO on synthetic NRO
        (zero X18_RENAME rows!), verifying whole-fn + loop-region auto-discovery, DM_X18_AUTO=0 opt-out,
        and Unicorn execution comparing DM_X18_RENAME=0 vs 1."""
        assert uc is not None and arm is not None
        bid = 'c13c13c13c13c13c13c13c13c13c13c1'

        # Function 1 (0x100): whole-function candidate with 26 x18 sites in a loop
        f1 = [STP_PRE(29, 30, 31, -16), 0x910003FD]
        for k in range(26):
            f1.append(ADDI(18, 18, (k % 7) + 1))
        f1 += [
            sub_w_imm(0, 0, 1),
            cbnz_w(0, 0x100 + 4 * (2 + 26 + 1), 0x108),
            MOVX(0, 18),
            LDP_POST(29, 30, 31, 16),
            RET,
        ]

        # Function 2 (0x300): refused whole-fn (reads stack arg [sp, #0x20] above entry sp!),
        # contains a call-free loop [0x30c, 0x380) with 26 x18 sites + [sp, #0x08] shift!
        f2 = [
            STP_PRE(29, 30, 31, -32),                       # 0x300
            LDRX(4, 31, 0x20 // 8),                         # 0x304: stack arg above entry sp -> refuses whole-fn!
            STRX(4, 31, 0x10 // 8),                         # 0x308: save at [sp, #0x10]
            # loop [0x30c, 0x380):
            LDRX(5, 31, 0x10 // 8),                         # 0x30c: [sp, #0x10] -> shifted to [sp, #0x20]
            add_x_reg(18, 18, 5),                           # 0x310
        ]
        for k in range(25):
            f2.append(ADDI(18, 18, (k % 5) + 1))
        f2 += [
            sub_w_imm(0, 0, 1),
            cbnz_w(0, 0x300 + 4 * (5 + 25 + 1), 0x30c),
            MOVX(0, 18),
            LDP_POST(29, 30, 31, 32),
            RET,
        ]

        raw = image({0x100: f1, 0x300: f2})
        raw[0x1100:0x111C] = raw[0x20:0x3C]
        struct.pack_into('<I', raw, 4, 0x1100)
        struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x300C + 2 * 8 - 0x1100)
        raw[0x10:0x14] = b'NRO0'
        struct.pack_into('<I', raw, 0x18, len(raw))
        struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
        raw[0x40:0x50] = bytes.fromhex(bid)

        with tempfile.TemporaryDirectory() as tmp:
            tpath = pathlib.Path(tmp)
            tools = tpath / 'dm/tools'
            prof = tpath / 'dm/games/TESTW13'
            tools.mkdir(parents=True)
            prof.mkdir(parents=True)
            for f in TOOLS.iterdir():
                if f.is_file():
                    shutil.copy2(f, tools / f.name)
            (prof / 'game.tsv').write_text('')
            (prof / 'patches.py').write_text('BINDING = []\n')  # ZERO X18_RENAME rows!
            src = tpath / 'main.nro'
            src.write_bytes(raw)

            # 1. With DM_X18_AUTO=24 (default): auto-discovers 1 whole-fn + 1 loop region
            out_on = tpath / 'out_on'
            out_on.mkdir()
            env_base = os.environ | {'DM_GAME': 'TESTW13', 'DM_GAMES_DIR': '', 'DM_REWRITE_J': '1'}
            r_on = subprocess.run(
                [sys.executable, str(tools / 'patch_nso.py'), str(src), str(out_on), 'main'],
                env=env_base, capture_output=True, text=True, check=True,
            )
            self.assertNotIn('[RED]', r_on.stdout)
            self.assertIn('1 whole functions', r_on.stdout)
            self.assertIn('1 loop regions', r_on.stdout)
            fx_on = dict(
                line[2:].split('\t') for line in (out_on / 'main.fixups.tsv').read_text().splitlines()
                if line.startswith('# ')
            )
            self.assertEqual(fx_on['ENV:DM_X18_RENAME:1:1:1'], f'{xr.STATE_WORD:#x}')
            self.assertIn('SWITCH_STATE_OFF', fx_on)
            changed_txt = (out_on / 'main.changed.tsv').read_text()
            self.assertIn('0x100\t', changed_txt)
            self.assertIn('0x30c\t', changed_txt)

            # 2. With DM_X18_AUTO=0: completely disabled, no SWITCH_STATE_OFF
            out_off = tpath / 'out_off'
            out_off.mkdir()
            r_off = subprocess.run(
                [sys.executable, str(tools / 'patch_nso.py'), str(src), str(out_off), 'main'],
                env=env_base | {'DM_X18_AUTO': '0'}, capture_output=True, text=True, check=True,
            )
            self.assertNotIn('x18 auto-rename', r_off.stdout)
            fx_off = dict(
                line[2:].split('\t') for line in (out_off / 'main.fixups.tsv').read_text().splitlines()
                if line.startswith('# ')
            )
            self.assertNotIn('SWITCH_STATE_OFF', fx_off)
            self.assertNotIn('ENV:DM_X18_RENAME:1:1:1', fx_off)

            # 3. Unicorn execution of patched.bin across 200 trials (100 f1 + 100 f2): DM_X18_RENAME=0 vs 1
            patched = (out_on / 'main.patched.bin').read_bytes()
            kp = int(fx_on['KEY_PAGE_OFF'], 16)
            sw_page = int(fx_on['SWITCH_STATE_OFF'], 16)
            rng = random.Random(20261303)
            gpr_ids = _all_gpr_ids()

            for fn_entry in (0x100, 0x300):
                for _ in range(100):
                    iters = rng.randint(1, 8)
                    init_k18 = rng.getrandbits(64)
                    stack_arg = rng.getrandbits(64)
                    init_x16 = rng.getrandbits(64)
                    init_x17 = rng.getrandbits(64)

                    def run_sw(sw_val, fn_entry=fn_entry, iters=iters, init_k18=init_k18,
                               stack_arg=stack_arg, init_x16=init_x16, init_x17=init_x17):
                        assert uc is not None and arm is not None
                        mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                        img_sz = (len(patched) + 0xFFFF) & ~0xFFFF
                        mu.mem_map(0, max(img_sz, 0x40000))
                        mu.mem_map(self.TSD_PAGE, 0x10000)
                        mu.mem_map(self.STACK_BASE, 0x20000)
                        mu.mem_write(0, patched)
                        for k, idx in self.KEY_INDEX.items():
                            mu.mem_write(kp + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                        mu.mem_write(self.TSD_PAGE + self.SLOT['K18'], struct.pack('<Q', init_k18))
                        mu.mem_write(sw_page + xr.STATE_WORD, struct.pack('<I', sw_val))
                        mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, self.TSD_PAGE)
                        sp0 = self.STACK_BASE + 0x18000
                        mu.mem_write(sp0, struct.pack('<Q', stack_arg))
                        mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
                        mu.reg_write(gpr_ids[0], iters)
                        mu.reg_write(gpr_ids[16], init_x16)
                        mu.reg_write(gpr_ids[17], init_x17)
                        mu.reg_write(gpr_ids[18], 0xBAD0BEEF18181818)
                        mu.reg_write(gpr_ids[30], self.SENTINEL_LR)
                        mu.emu_start(fn_entry, self.SENTINEL_LR, count=200000)
                        x0 = mu.reg_read(gpr_ids[0])
                        k18_end = struct.unpack('<Q', bytes(mu.mem_read(self.TSD_PAGE + self.SLOT['K18'], 8)))[0]
                        sp_end = mu.reg_read(arm.UC_ARM64_REG_SP)
                        return x0, k18_end, sp_end

                    self.assertEqual(run_sw(0), run_sw(1))

    @unittest.skipUnless(OOT_MAIN.is_file(), 'local Ocarina of Time v131072 main NSO not present')
    def test_suite_d_real_oot_kernels_600_trials(self):
        """Suite D (600 trials = 200 x 3 real OOT v131072 kernels):
        1. hclObjectSpaceDeformerCpu loop 0x1cc8cbc..0x1cc9acc (2 live adr switches, 134 x18 sites)
        2. 0x1b5d240 switch loop 0x1b5d36c..0x1b61858 (4 live adr switches, 80 sp shifts, 387 x18 sites)
        3. BaseProcExecutor loop 0x69147c..0x691be0 ([sp, #0x4c/#0x50], 8 fp->sp rewrites, 101 x18 sites)"""
        assert uc is not None and arm is not None
        import nso
        import nso_code
        mod = nso.load(OOT_MAIN.read_bytes(), 'main')
        img = mod.image
        fends = dict((s, e) for s, e in nso_code.fde_ranges(img) if e <= mod.text_end)
        gpr_ids = _all_gpr_ids()
        vec_ids = _all_vec_ids()
        rng = random.Random(20261304)

        def run_real_loop(fn_start, loop_lo, loop_hi, exit_addrs, rodata_ranges, trials, setup_fn,
                          check_mem_ranges, adr_regs=()):
            fn_end = fends[fn_start]
            fn_insl = list(MD.disasm(bytes(img[fn_start:fn_end]), fn_start))
            sw = xr.resolve_adr_switches(img, fn_insl, fn_start, fn_end)
            fp_deltas = xr._fn_fp_delta_at(fn_insl, fn_start, sw)
            lp = xr.plan_loop(
                img, loop_lo, loop_hi, md=MD, switches=sw, allow_tpidr=True, fp_delta=fp_deltas.get(loop_lo),
            )
            patch_base = 0x05000000
            copy_base = patch_base + 4 * xr.LOOP_STUB_WORDS
            key_page = 0x06000000
            state_page = 0x06004000
            tsd_page = 0x07000000
            stack_base = 0x08000000
            data_base = 0x09000000
            out_words, _, off = xr.build_loop(
                lp, patch_base, key_page, self.KEY_INDEX['K18'], state_page,
                ktls_index=self.KEY_INDEX['KTLS'], ktlr_index=self.KEY_INDEX['KTLR'],
            )
            first_w = struct.unpack_from('<I', img, loop_lo)[0]
            rel = xr.relocate_entry(first_w, loop_lo, patch_base + 4 * off)
            self.assertIsNotNone(rel)
            assert rel is not None
            out_words[off] = rel
            patch_bytes = struct.pack(f'<{len(out_words)}I', *out_words)

            code_page_lo = loop_lo & ~0xFFF
            code_page_hi = (max(loop_hi, max(exit_addrs) + 4) + 0xFFF) & ~0xFFF
            stop_set = set(exit_addrs)

            for _ in range(trials):
                init_gprs = {r: rng.getrandbits(64) for r in range(31)}
                init_vecs = [rng.getrandbits(128) for _ in range(32)]
                init_nzcv = rng.randint(0, 15) << 28
                init_k18 = rng.getrandbits(64)
                init_gprs[18] = init_k18
                sp0 = stack_base + 0x18000
                data_buf = bytearray(0x40000)
                stack_buf = bytearray(0x800)
                setup_fn(init_gprs, init_vecs, data_buf, stack_buf, data_base, sp0, rng)

                def exec_mode(mode, init_gprs=init_gprs, init_vecs=init_vecs, init_nzcv=init_nzcv,
                              init_k18=init_k18, data_buf=data_buf, stack_buf=stack_buf, sp0=sp0):
                    assert uc is not None and arm is not None
                    mu = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
                    mu.mem_map(code_page_lo, code_page_hi - code_page_lo)
                    mu.mem_write(code_page_lo, bytes(img[code_page_lo:code_page_hi]))
                    for r_lo, r_hi in rodata_ranges:
                        p_lo = r_lo & ~0xFFF
                        p_hi = (r_hi + 0xFFF) & ~0xFFF
                        mu.mem_map(p_lo, p_hi - p_lo)
                        mu.mem_write(p_lo, bytes(img[p_lo:p_hi]))
                    mu.mem_map(patch_base, 0x40000)
                    mu.mem_write(patch_base, patch_bytes)
                    mu.mem_map(key_page, 0x10000)
                    mu.mem_map(tsd_page, 0x10000)
                    mu.mem_map(stack_base, 0x20000)
                    mu.mem_map(data_base, 0x40000)
                    mu.mem_write(data_base, bytes(data_buf))
                    mu.mem_write(sp0, bytes(stack_buf))
                    for k, idx in self.KEY_INDEX.items():
                        mu.mem_write(key_page + 8 * idx, struct.pack('<Q', self.SLOT[k]))
                    mu.mem_write(tsd_page + self.SLOT['K18'], struct.pack('<Q', init_k18))
                    mu.mem_write(state_page + xr.STATE_WORD, struct.pack('<I', 1 if mode == 'copy' else 0))
                    mu.reg_write(arm.UC_ARM64_REG_TPIDRRO_EL0, tsd_page)
                    mu.reg_write(arm.UC_ARM64_REG_SP, sp0)
                    for r, val in init_gprs.items():
                        mu.reg_write(gpr_ids[r], val)
                    for i, v in enumerate(init_vecs):
                        _write_vec(mu, vec_ids[i], v)
                    mu.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

                    hit_exit = [None]
                    def on_exit(uc_inst, address, size, user_data):
                        if address in stop_set:
                            hit_exit[0] = address
                            uc_inst.emu_stop()
                    for ex in exit_addrs:
                        mu.hook_add(uc.UC_HOOK_CODE, on_exit, begin=ex, end=ex + 4)

                    if mode == 'oracle':
                        mu.emu_start(loop_lo, 0, count=200000)
                        k18_end = mu.reg_read(gpr_ids[18])
                    else:
                        mu.mem_write(loop_lo, struct.pack('<I', B(loop_lo, patch_base)))
                        brk_fill = struct.pack('<I', 0xD4200020) * ((loop_hi - loop_lo - 4) // 4)
                        mu.mem_write(loop_lo + 4, brk_fill)
                        mu.reg_write(gpr_ids[18], 0xDEADBEEFCAFEBABE)
                        mu.emu_start(loop_lo, 0, count=200000)
                        k18_end = struct.unpack('<Q', bytes(mu.mem_read(tsd_page + self.SLOT['K18'], 8)))[0]

                    self.assertIn(hit_exit[0], stop_set, f'loop {loop_lo:#x} did not reach expected exit')
                    res_gprs = {}
                    for r in range(31):
                        if r == 18:
                            continue
                        v = mu.reg_read(gpr_ids[r])
                        if mode == 'copy' and r in adr_regs and copy_base <= v < copy_base + (loop_hi - loop_lo):
                            v = loop_lo + (v - copy_base)
                        res_gprs[r] = v
                    res_vecs = [_read_vec(mu, vid) for vid in vec_ids]
                    res_nzcv = mu.reg_read(arm.UC_ARM64_REG_NZCV) & 0xF0000000
                    res_sp = mu.reg_read(arm.UC_ARM64_REG_SP)
                    mem_chk = tuple(bytes(mu.mem_read(data_base + o, ln)) for o, ln in check_mem_ranges)
                    return hit_exit[0], res_gprs, res_vecs, res_nzcv, res_sp, k18_end, mem_chk

                self.assertEqual(exec_mode('oracle'), exec_mode('copy'))
            return lp

        # D1 (200 trials): hclObjectSpaceDeformerCpu loop 0x1cc8cbc..0x1cc9acc (all 1..10 bones via 2 adr switches!)
        def setup_hcl(g, vecs, d, stk, db, sp0, r):
            n_verts = r.randint(2, 8)
            # Layout in data_base:
            # +0x000: x21 struct, +0x200: x20 struct, +0x400: x27 in_verts (16B each),
            # +0x800: vtx_indices (u16), +0x900: bone_headers (8B each: u32 off, u8 n_bones),
            # +0x1000: x10 bone_buf_1_4 (4B entries: u16 bone_idx, u8 weight, u8 pad),
            # +0x2000: x11 bone_buf_5_10 (4B entries: u16 bone_idx, u8 weight, u8 pad),
            # +0x3000: x28 bone matrices (16 bones * 64B), +0x4000: pos_out, +0x5000: nrm_out
            struct.pack_into('<Q', d, 0x120, db + 0x2000)   # [x21 + 0x120] = x11
            struct.pack_into('<Q', d, 0x130, db + 0x800)    # [x21 + 0x130] = vtx_indices
            struct.pack_into('<Q', d, 0x140, db + 0x900)    # [x21 + 0x140] = bone_headers
            struct.pack_into('<i', d, 0x148, n_verts)       # [x21 + 0x148] = n_verts
            struct.pack_into('<I', d, 0x154, 0)             # [x21 + 0x154] = base_vtx
            struct.pack_into('<Q', d, 0x218, db + 0x4000)   # [x20 + 0x18] = pos_out
            struct.pack_into('<B', d, 0x224, 16)            # [x20 + 0x24] = pos_stride
            struct.pack_into('<Q', d, 0x240, db + 0x5000)   # [x20 + 0x40] = nrm_out
            struct.pack_into('<B', d, 0x24c, 16)            # [x20 + 0x4c] = nrm_stride
            # Fill 16 randomized finite bone matrices
            for bi in range(16 * 16):
                struct.pack_into('<f', d, 0x3000 + 4 * bi, r.uniform(-2.0, 2.0))
            # Fill vertices covering bone counts 0..10 (exercises BOTH ldrb 1..4 & ldrh 5..10 switches!)
            for vi in range(n_verts):
                nb = r.randint(0, 10)
                struct.pack_into('<H', d, 0x800 + 2 * vi, vi)
                struct.pack_into('<IB', d, 0x900 + 8 * vi, vi * 12, nb)
                for h in range(8):
                    struct.pack_into('<h', d, 0x400 + 16 * vi + 2 * h, r.randint(-1000, 1000))
                for k in range(12):
                    struct.pack_into('<HBB', d, 0x1000 + 4 * (vi * 12 + k), r.randint(0, 15), r.randint(1, 255), 0)
                    struct.pack_into('<HBB', d, 0x2000 + 4 * (vi * 12 + k), r.randint(0, 15), r.randint(1, 255), 0)
            g[9] = 0
            g[10] = db + 0x1000
            g[11] = db + 0x2000
            g[12] = db + 0x2002
            g[13] = 0x3E99F22                               # real OOT ldrb switch table
            g[14] = 0x37800000                              # 1/65536 float scale
            g[15] = 0x3E99F16                               # real OOT ldrh switch table
            g[20] = db + 0x200
            g[21] = db + 0x000
            g[27] = db + 0x400
            g[28] = db + 0x3000
            # v0 = 1/255.0 float pair, v1 = 0
            f255 = struct.unpack('<I', struct.pack('<f', 1.0 / 255.0))[0]
            vecs[0] = f255 | (f255 << 32)
            vecs[1] = 0

        lp_hcl = run_real_loop(
            0x1CC7DE0, 0x1CC8CBC, 0x1CC9ACC, [0x1CCC6B0], [(0x3E99000, 0x3E9A000)],
            200, setup_hcl, [(0x4000, 0x200), (0x5000, 0x200)], adr_regs=(2,),
        )
        self.assertEqual(lp_hcl['sites'], 134)
        self.assertEqual(lp_hcl['br_in'], 2)

        # D2 (200 trials): 0x1b5d240 switch loop 0x1b5d36c..0x1b61858 (80 sp shifts + 4 adr switches!)
        def setup_1b5d(g, vecs, d, stk, db, sp0, r):
            # Exact register contract from 0x1b5d304..0x1b5d368 entering 0x1b5d36c:
            # x2 = 0x3e20000 (real OOT .rodata SIMD bitmasks), w3 = 0x30 (48B stride),
            # x8 -> 16*u16 vertex indices per iter, x14 -> vertex positions, x19 -> output struct,
            # x23 = x19 + 0x18, x26 -> params, x10 = x26 + 0x80, x11 = x26 + 0x70
            for off_s in range(0, 0x400, 8):
                struct.pack_into('<Q', stk, off_s, db + 0x1000)
            struct.pack_into('<Q', d, 0x1000, db + 0x2000)
            for fo in range(0x2000, 0x2800, 4):
                struct.pack_into('<f', d, fo, r.uniform(-2.0, 2.0))
            for fo in range(0x1008, 0x1c00, 4):
                struct.pack_into('<f', d, fo, r.uniform(0.1, 2.0))
            for idx_i in range(0, 0x100, 2):
                struct.pack_into('<H', d, 0x3400 + idx_i, r.randint(0, 15))
            struct.pack_into('<Q', d, 0x3000, db + 0x4000)
            struct.pack_into('<Q', d, 0x3008, db + 0x4400)
            struct.pack_into('<Q', d, 0x3010, db + 0x4800)
            struct.pack_into('<Q', d, 0x3018, db + 0x4C00)
            struct.pack_into('<H', d, 0x3020, 0)
            g[2] = 0x3E20000
            g[3] = 0x30
            g[8] = db + 0x3400
            g[9] = 0
            g[10] = db + 0x1080
            g[11] = db + 0x1070
            g[14] = db + 0x2000
            g[19] = db + 0x3000
            g[20] = 0x40 * r.randint(1, 3)                  # 1..3 iterations -> exits cleanly at 0x1b6b9c4
            g[23] = db + 0x3018
            g[25] = db + 0x2000
            g[26] = db + 0x1000
            for ri in (0, 1, 4, 5, 6, 7, 12, 13, 15, 16, 17, 21, 22, 24, 27, 28):
                g[ri] = db + 0x2000
            for vi in range(32):
                f_val = struct.unpack('<I', struct.pack('<f', r.uniform(0.1, 1.0)))[0]
                vecs[vi] = f_val | (f_val << 32) | (f_val << 64) | (f_val << 96)

        lp_1b5d = run_real_loop(
            0x1B5D240, 0x1B5D36C, 0x1B61858, [0x1B6B9C4], [(0x3E20000, 0x3E22000), (0x3E98000, 0x3E9A000)],
            200, setup_1b5d, [(0x4000, 0x200), (0x4C00, 0x200)], adr_regs=(12, 14, 15),
        )
        self.assertEqual(lp_1b5d['sites'], 387)
        self.assertEqual(lp_1b5d['br_in'], 4)
        self.assertEqual(lp_1b5d['sp_rewrites'], 80)

        # D3 (200 trials): BaseProcExecutor loop 0x69147c..0x691be0 ([sp, #0x4c/#0x50] + 8 fp->sp + 101 x18 sites!)
        def setup_bpe(g, vecs, d, stk, db, sp0, r):
            # x29 == sp0 + 0xb0; [sp + 0x4c] == w14 compare, [sp + 0x50] == ptr loaded into x18!
            fp_off = 0xB0
            g[29] = sp0 + fp_off
            g[30] = r.choice([0, 1])                        # exercises both w30==1 and w30!=1 paths
            g[8] = r.choice([6, 7])                         # exercises x8==7 ([sp, #0x4c/#0x50]) & x8==6!
            g[26] = 0x20                                    # stride for madd x16, x8, x26, x10
            g[10] = db + 0x1000
            g[11] = db + 0x1400
            g[7] = db + 0x1500
            g[9] = 0
            g[12] = r.randint(0, 3)
            g[19] = db + 0x2000
            struct.pack_into('<I', d, 0x2000 + 0x2F0, 2)
            struct.pack_into('<Q', d, 0x2000 + 0x2F8, db + 0x1000)
            # Frame locals relative to x29 = sp0 + 0xb0:
            # [x29 - 0x54] = stk[0x5c] (skip flag), [x29 - 0x50] = stk[0x60] (w18 match),
            # [x29 - 0x40] = stk[0x70], [x29 - 0x38] = stk[0x78] (max x8), [x29 - 0x30] = stk[0x80] (saved x18)
            w18_match = g[18] & 0xFFFFFFFF
            struct.pack_into('<I', stk, 0x5C, r.choice([0, 1]))
            struct.pack_into('<Q', stk, 0x60, w18_match if r.random() < 0.8 else (w18_match ^ 1))
            struct.pack_into('<Q', stk, 0x70, r.choice([6, 7, 9]))
            struct.pack_into('<Q', stk, 0x78, 8)
            struct.pack_into('<Q', stk, 0x80, g[18])
            # [x29 - 0x28 + 4*idx] = stk[0x88 + 4*idx]: small index 0..3
            for idx in range(4):
                struct.pack_into('<I', stk, 0x88 + 4 * idx, r.randint(0, 3))
            # [sp + 0x4c] = compare value, [sp + 0x50] = pointer to array of 64B structs
            struct.pack_into('<I', stk, 0x4C, w18_match if r.random() < 0.5 else (w18_match ^ 1))
            struct.pack_into('<Q', stk, 0x50, db + 0x1600)
            # Populate [x10 + x8 * 0x20] entries (set [x16 + 0x10] = 0 so inner loop takes clean exit path
            # after executing all sp/fp/x18 header logic, and verify exact state across iterations!)
            for slot in range(10):
                struct.pack_into('<Q', d, 0x1000 + slot * 0x20 + 0x08, db + 0x1800)
                struct.pack_into('<I', d, 0x1000 + slot * 0x20 + 0x10, 0)
                struct.pack_into('<Q', d, 0x1400 + (slot + 1) * 8, db + 0x1580)
            struct.pack_into('<Q', d, 0x1500, db + 0x1580)
            for k in range(4):
                struct.pack_into('<Q', d, 0x1600 + k * 0x40, db + 0x1580)
            struct.pack_into('<I', d, 0x1580 + 0x10, r.randint(0, 100))

        lp_bpe = run_real_loop(
            0x690E80, 0x69147C, 0x691BE0, [0x691BE0], [],
            200, setup_bpe, [(0x1580, 0x40)],
        )
        self.assertEqual(lp_bpe['R'], 29)
        self.assertEqual(lp_bpe['sites'], 101)
        self.assertEqual(lp_bpe['sp_rewrites'], 2)
        self.assertEqual(lp_bpe['fp_rewrites'], 8)


if __name__ == '__main__':
    unittest.main()
