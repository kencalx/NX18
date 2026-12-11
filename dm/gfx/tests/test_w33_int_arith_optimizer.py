#!/usr/bin/env python3
"""Wave 33 Track 3 (W33-3): Z3-proven Post-SSA IntegerArithmeticOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed):
   - Rule 1: Integer Multiply strength reduction & sign/chain folding:
     x * -1 == -x, x * (1 << k) == x << k for all k in 1..31 (including INT32_MIN = 1 << 31),
     (-x) * (-y) == x * y, (-x) * c == x * (-c), (x * c1) * c2 == x * (c1 * c2),
     plus SAT negative control proving SDiv(x, 2^k) != x >>s k.
   - Rule 2: Integer Add / Subtract / Negate cancellation & sign rules:
     (x + y) - y == x, (y + x) - y == x, x - (x - y) == y, (x - y) + y == x, y + (x - y) == x,
     0 - x == -x, x - (-y) == x + y, x + (-y) == x - y, (-y) + x == x - y,
     (-x) - (-y) == y - x, -(x - y) == y - x,
     plus SAT negative control proving IEEE-754 FP32 0.0f - x != -x at x = +0.0f.
   - Rule 3: Shift-pair zero-extend & shift-mask dead-bit folding for all c in 1..31:
     (x << c) >>u c == x & (0xFFFFFFFF >> c),
     (x & mask) << c -> 0 / x << c, (x & mask) >>u c -> 0 / x >>u c,
     (x << c) & mask -> 0 / x << c, (x >>u c) & mask -> 0 / x >>u c.
   - Rule 4: Constant-range BitfieldExtractU32 / BitfieldExtractS32 / BitfieldInsert
     (offset >= 0, count >= 0, offset + count <= 32):
     count == 0, offset == 0 & count == 32, BFE_U(x, 0, count) -> x & ((1 << count) - 1),
     BFE_U/S(x, offset, 32 - offset) -> x >>u/>>s offset.
   - Rule 5: Integer Clamp / ClampU32 open & equal-bound reductions, nested constant
     Minimum*/Maximum* folding & inverted-bound collapse, and integer SAbs(-x) == SAbs(x),
     SAbs(SAbs(x)) == SAbs(x), plus SAT negative control proving SMax(SAbs(x), 0) != SAbs(x)
     at INT32_MIN (0x80000000).
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering both sm53 and sm86):
   - Power-of-2 multiply -> OpShiftLeftLogical (0 OpIMul)
   - Multiply by -1 -> OpSNegate (0 OpIMul)
   - Chained multiply (x * 3) * 5 -> x * 15 (1 OpIMul)
   - Additive cancellation (x + y) - y -> x (0 OpIAdd, 0 OpISub) and 0 - x -> -x (0 OpISub, 1 OpSNegate)
   - Shift-pair zero-extend (x << 16) >>u 16 -> x & 0xFFFF (0 OpShiftLeftLogical, 0 OpShiftRightLogical, 1 OpBitwiseAnd)
   - Dead pre-mask (x & 0xFFFF) << 16 -> x << 16 (0 OpBitwiseAnd, 1 OpShiftLeftLogical)
   - BFE.U32 with offset=0 -> OpBitwiseAnd (0 OpBitFieldUExtract)
   - BFE.U32 with offset+count==32 -> OpShiftRightLogical (0 OpBitFieldUExtract)
   - Nested IMNMX constant fold & inverted clamp collapse
   - dmsh_rewrite.bit0_mask preservation (`(x & 1) != 0 ? -1 : 0`)
   - Every emitted SPIR-V module validated with spirv-val.
"""
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

try:
    import z3
except ImportError:
    z3 = None

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain  # noqa: E402
import dmsh_rewrite  # noqa: E402

PT, RZ = 7, 255
LT, EQ, LE, GT, NE, GE = 1, 2, 3, 4, 5, 6
SCHED = 0x001f8000fc0007e0
NOP = 0x50b0000000070f00
EXIT = 0xe30000000007000f
SR_TID_X = 0x21
SR_TID_Y = 0x22
SR_TID_Z = 0x23

# SPIR-V core opcode numbers
OP_EXT_INST = 12
OP_FUNCTION = 54
OP_FUNCTION_END = 56
OP_SNEGATE = 126
OP_IADD = 128
OP_ISUB = 130
OP_IMUL = 132
OP_LOGICAL_NOT = 168
OP_SELECT = 169
OP_SHIFT_RIGHT_LOGICAL = 194
OP_SHIFT_RIGHT_ARITHMETIC = 195
OP_SHIFT_LEFT_LOGICAL = 196
OP_BITWISE_AND = 199
OP_BITFIELD_INSERT = 201
OP_BITFIELD_SEXTRACT = 202
OP_BITFIELD_UEXTRACT = 203

# GLSL.std.450 extended instruction numbers
GLSL_SABS = 5
GLSL_UMIN = 38
GLSL_SMIN = 39
GLSL_UMAX = 41
GLSL_SMAX = 42
GLSL_UCLAMP = 44
GLSL_SCLAMP = 45


# ---- Maxwell (sm53) compact encoders ----

def _op(top, shift, **fields):
    bit = dict(rd=0, a=8, b=20, c=39, guard=16)
    v = top << shift | PT << 16
    for k, value in fields.items():
        v |= value << bit[k]
    return v


def _imm20(val):
    u = val & 0xFFFFF
    return ((u & 0x7FFFF) << 20) | (((u >> 19) & 1) << 56)


def m_s2r(rd, sreg=SR_TID_X):
    return _op(0xf0c8, 48, rd=rd) | (sreg << 20)


def m_iadd_r(rd, a, b, avg_mode=0):
    # avg_mode: 0=None, 1=NegB, 2=NegA
    return _op(0x5c1, 52, rd=rd, a=a, b=b) | (avg_mode << 48)


def m_imul_i(rd, a, imm, signed=True):
    # InstTable: 0011_100x_0011_1... -> 0x707 << 51, ASigned=40, BSigned=41, Hilo=39 (0=low)
    return _op(0x707, 51, rd=rd, a=a) | _imm20(imm) | (int(signed) << 40) | (int(signed) << 41)


def m_lop_i(rd, a, imm, lop_code, neg_a=False, neg_b=False):
    # lop_code: 0=AND, 1=OR, 2=XOR, 3=PASS_B
    return _op(0x384, 52, rd=rd, a=a) | _imm20(imm) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_shl_i(rd, a, imm, wrap=True):
    # InstTable: 0011_100x_0100_1... -> 0x709 << 51, M(wrap)=39
    return _op(0x709, 51, rd=rd, a=a) | _imm20(imm) | (int(wrap) << 39)


def m_shr_i(rd, a, imm, signed=False, wrap=True):
    # InstTable: 0011_100x_0010_1... -> 0x705 << 51, M(wrap)=39, Signed=48
    return _op(0x705, 51, rd=rd, a=a) | _imm20(imm) | (int(wrap) << 39) | (int(signed) << 48)


def m_bfe_i(rd, a, offset, count, signed=False):
    # InstTable: 0011_100x_0000_0... -> 0x380 << 52, Signed=48
    packed = ((count & 0xFF) << 8) | (offset & 0xFF)
    return _op(0x380, 52, rd=rd, a=a) | _imm20(packed) | (int(signed) << 48)


def m_imnmx_i(rd, a, imm, signed=True, p_src=PT, p_inv=False):
    # InstTable: 0011_100x_0010_0... -> 0x382 << 52, Signed=48, SrcPred=39..41, SrcPredInv=42
    return _op(0x382, 52, rd=rd, a=a) | _imm20(imm) | (int(signed) << 48) | (p_src << 39) | (int(p_inv) << 42)


def m_isetp_r(a, b, cmp_code, signed=True, p_dst=0, p_dst2=PT, p_in=PT, bop=0):
    return (
        _op(0x5b6, 52, a=a, b=b)
        | (cmp_code << 49)
        | (int(signed) << 48)
        | (bop << 45)
        | (p_in << 39)
        | (p_dst << 3)
        | p_dst2
    )


def m_sel_r(rd, a, b, p_src=0, p_inv=False):
    return _op(0x5ca, 52, rd=rd, a=a, b=b) | (p_src << 39) | (int(p_inv) << 42)


def m_sel_i(rd, a, imm, p_src=0, p_inv=False):
    return _op(0x38a, 52, rd=rd, a=a) | _imm20(imm) | (p_src << 39) | (int(p_inv) << 42)


def m_sts(rd, offset):
    return _op(0xef58, 48, rd=rd, a=RZ) | (4 << 48) | (offset << 20)


def sm53_code(*insts):
    out = b''
    for k in range(0, len(insts), 3):
        out += struct.pack('<4Q', SCHED, *(tuple(insts[k:k + 3]) + (NOP, NOP))[:3])
    return out


# ---- Ampere (sm86) compact encoders ----

_M64 = (1 << 64) - 1
_A_CTRL_HI = (1 << 41) | (7 << 46) | (7 << 49) | (0x3F << 52)


def _a_raw(lo, hi, pred=PT, pred_inv=False):
    lo_out = (lo & ~(0xF << 12)) | ((pred & 7) << 12) | (int(pred_inv) << 15)
    hi_out = (hi & ((1 << 41) - 1)) | _A_CTRL_HI
    return hi_out, lo_out


def a_s2r(rd, sreg=SR_TID_X):
    return _a_raw(0x919 | ((rd & 0xFF) << 16), (sreg & 0xFF) << 8)


def a_iadd3_r(rd, ra, rb, rc=RZ, neg_a=False, neg_b=False):
    # Form-1 IADD3 (0x210): neg_a=hi bit 8, neg_b=lo bit 63, pred out PT at 81..86, pred in !PT at 87..90
    lo = 0x210 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32) | (int(neg_b) << 63)
    hi = (rc & 0xFF) | (int(neg_a) << 8) | (0x7FFE << 13)
    return _a_raw(lo, hi)


def a_imad_i(rd, ra, imm32, rc=RZ, neg_c=False):
    # Form-4 IMAD (0x824): A=ra(24..31), B=Imm32(32..63), C=rc(64..71), neg_c=75(hi 11), pd=PT(81..83=hi 17..19)
    lo = 0x824 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (int(neg_c) << 11) | (PT << 17)
    return _a_raw(lo, hi)


def a_lop3_i(rd, ra, imm32, rc, lut):
    # Form-4 LOP3.LUT (0x812): Imm32=32..63, lut=72..79
    lo = 0x812 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | ((lut & 0xFF) << 8) | (0x078E << 16)
    return _a_raw(lo, hi)


def a_shf_i(rd, ra, imm32, rc, right=False, high=False, signed=False, wrap=True):
    # Form-4 SHF (0x819): type(73..74=hi 9..10: 2=I32, 3=U32), wrap=75(hi 11), right=76(hi 12), high=80(hi 16)
    ty = 2 if signed else 3
    lo = 0x819 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (ty << 9) | (int(wrap) << 11) | (int(right) << 12) | (int(high) << 16)
    return _a_raw(lo, hi)


def a_sgxt_i(rd, ra, imm32, signed=False, wrap=False):
    # Form-4 SGXT (0x81a): A=ra, B=Imm32, signed=73(hi 9), wrap=75(hi 11)
    lo = 0x81a | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (int(signed) << 9) | (int(wrap) << 11)
    return _a_raw(lo, hi)


def a_idp_i(rd, ra, imm32, rc=RZ, two=True, hi_b=False, signed_a=False, signed_b=False):
    # Form-4 IDP (0x826): A=ra, B=Imm32, C=rc, signedA=73(hi 9), signedB=74(hi 10), two=76(hi 12), hi_b=77(hi 13)
    lo = 0x826 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (int(signed_a) << 9) | (int(signed_b) << 10) | (int(two) << 12) | (int(hi_b) << 13)
    return _a_raw(lo, hi)


def a_imnmx_i(rd, ra, imm32, signed=True, p_src=PT, p_inv=False):
    # Form-4 IMNMX (0x817): A=ra, B=Imm32, signed=73(hi 9), p_src=87..89(hi 23..25), p_inv=90(hi 26)
    lo = 0x817 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (int(signed) << 9) | ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_isetp_r(ra, rb, cmp_code, signed=True, p_dst=0, p_dst2=PT, p_in=PT, p_in_inv=False, bop=0):
    lo = 0x20c | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (
        (int(signed) << 9)
        | ((bop & 3) << 10)
        | ((cmp_code & 7) << 12)
        | ((p_dst & 7) << 17)
        | ((p_dst2 & 7) << 20)
        | ((p_in & 7) << 23)
        | (int(p_in_inv) << 26)
    )
    return _a_raw(lo, hi)


def a_sel_r(rd, ra, rb, p_src=0, p_inv=False):
    lo = 0x207 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_sel_i(rd, ra, imm32, p_src=0, p_inv=False):
    lo = 0x807 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_sts(rb, offset):
    lo = 0x388 | (RZ << 24) | ((rb & 0xFF) << 32) | ((offset & 0xFFFFFF) << 40)
    hi = 4 << 9
    return _a_raw(lo, hi)


def a_exit():
    return 0x03ffe20003800000, 0x000000000000794d


def sm86_code(*insts):
    return b''.join(struct.pack('<QQ', lo & _M64, hi & _M64) for hi, lo in insts)


# ---- SPIR-V inspection helpers ----

def parse_spv(spv_bytes):
    words = struct.unpack(f'<{len(spv_bytes) // 4}I', spv_bytes)
    insts = []
    i, n = 5, len(words)
    while i < n:
        w0 = words[i]
        wc = w0 >> 16
        op = w0 & 0xFFFF
        if wc == 0 or i + wc > n:
            break
        insts.append((op, words[i:i + wc]))
        i += wc
    return insts


def inspect_spv(spv_bytes):
    insts = parse_spv(spv_bytes)
    in_fn = False
    fn_counts = {}
    glsl_counts = {}

    for op, w in insts:
        if op == OP_FUNCTION:
            in_fn = True
        elif op == OP_FUNCTION_END:
            in_fn = False
        elif in_fn:
            fn_counts[op] = fn_counts.get(op, 0) + 1
            if op == OP_EXT_INST and len(w) >= 5:
                glsl_counts[w[4]] = glsl_counts.get(w[4], 0) + 1

    return {
        'fn_counts': fn_counts,
        'glsl_counts': glsl_counts,
    }


def find_spirv_cross():
    candidates = [
        os.environ.get('SPIRV_CROSS'),
        str(TOOLS / 'spirv_cross_bin/spirv-cross') if sys.platform != 'win32' else None,
        shutil.which('spirv-cross'),
    ]
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


def find_spirv_val():
    candidates = [
        os.environ.get('SPIRV_VAL'),
        shutil.which('spirv-val'),
        r'C:\VulkanSDK\1.4.363.0\Bin\spirv-val.exe' if sys.platform == 'win32' else None,
    ]
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


# ==============================================================================
# Part 1: Formal Z3 SMT Proofs (32-bit BitVec & negative controls)
# ==============================================================================

@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class IntegerArithmeticZ3Proofs(unittest.TestCase):
    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def _assert_sat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.sat, f'{msg}: expected counterexample (SAT), got {res}')

    @staticmethod
    def _smin(a, b):
        return z3.If(a <= b, a, b)

    @staticmethod
    def _smax(a, b):
        return z3.If(a >= b, a, b)

    @staticmethod
    def _umin(a, b):
        return z3.If(z3.ULE(a, b), a, b)

    @staticmethod
    def _umax(a, b):
        return z3.If(z3.UGE(a, b), a, b)

    def _sclamp(self, x, lo, hi):
        return self._smin(self._smax(x, lo), hi)

    def _uclamp(self, x, lo, hi):
        return self._umin(self._umax(x, lo), hi)

    @staticmethod
    def _sabs(x):
        return z3.If(x < z3.BitVecVal(0, 32), -x, x)

    @staticmethod
    def _bfe_u(x, offset, count):
        if count == 0:
            return z3.BitVecVal(0, 32)
        if offset == 0 and count == 32:
            return x
        bits = z3.Extract(offset + count - 1, offset, x)
        return z3.ZeroExt(32 - count, bits)

    @staticmethod
    def _bfe_s(x, offset, count):
        if count == 0:
            return z3.BitVecVal(0, 32)
        if offset == 0 and count == 32:
            return x
        bits = z3.Extract(offset + count - 1, offset, x)
        return z3.SignExt(32 - count, bits)

    @staticmethod
    def _bfi(base, ins, offset, count):
        if count == 0:
            return base
        if offset == 0 and count == 32:
            return ins
        mask = z3.BitVecVal((((1 << count) - 1) << offset) & 0xFFFFFFFF, 32)
        shifted_ins = (ins << z3.BitVecVal(offset, 32)) & mask
        return (base & ~mask) | shifted_ins

    def test_rule1_integer_multiply_and_sdiv_counterexample(self):
        x, y, c, c1, c2 = z3.BitVecs('x y c c1 c2', 32)
        m1 = z3.BitVecVal(-1, 32)
        int_min = z3.BitVecVal(0x80000000, 32)

        checks = [
            ('x * -1 == -x', (x * m1) != (-x)),
            ('-1 * x == -x', (m1 * x) != (-x)),
            ('(-x) * (-y) == x * y', ((-x) * (-y)) != (x * y)),
            ('(-x) * c == x * (-c)', ((-x) * c) != (x * (-c))),
            ('c * (-x) == x * (-c)', (c * (-x)) != (x * (-c))),
            ('(-x) * INT_MIN == x << 31', ((-x) * int_min) != (x << z3.BitVecVal(31, 32))),
            ('(x * c1) * c2 == x * (c1 * c2)', ((x * c1) * c2) != (x * (c1 * c2))),
            ('(c1 * x) * c2 == x * (c1 * c2)', ((c1 * x) * c2) != (x * (c1 * c2))),
            ('c2 * (x * c1) == x * (c1 * c2)', (c2 * (x * c1)) != (x * (c1 * c2))),
            ('c2 * (c1 * x) == x * (c1 * c2)', (c2 * (c1 * x)) != (x * (c1 * c2))),
        ]

        # Power-of-2 multiply for all k in 1..31 (including 1 << 31 == INT32_MIN)
        for k in range(1, 32):
            p2 = z3.BitVecVal(1 << k, 32)
            sh = z3.BitVecVal(k, 32)
            checks.append((f'x * (1 << {k}) == x << {k}', (x * p2) != (x << sh)))
            checks.append((f'(1 << {k}) * x == x << {k}', (p2 * x) != (x << sh)))

        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Negative control (SAT): signed division by 2^k truncates toward zero, NOT arithmetic shift right!
        for k in (1, 2, 3, 15, 30):
            s_ce = z3.Solver()
            p2 = z3.BitVecVal(1 << k, 32)
            sh = z3.BitVecVal(k, 32)
            s_ce.add((x / p2) != (x >> sh))
            self._assert_sat(s_ce, f'SDiv(x, 2^{k}) != x >>s {k} (negative odd dividends differ)')

    def test_rule2_additive_cancellation_and_fp32_sub_zero_counterexample(self):
        x, y = z3.BitVecs('x y', 32)
        z0 = z3.BitVecVal(0, 32)

        checks = [
            ('(x + y) - y == x', ((x + y) - y) != x),
            ('(y + x) - y == x', ((y + x) - y) != x),
            ('x - (x - y) == y', (x - (x - y)) != y),
            ('(x - y) + y == x', ((x - y) + y) != x),
            ('y + (x - y) == x', (y + (x - y)) != x),
            ('0 - x == -x', (z0 - x) != (-x)),
            ('x - (-y) == x + y', (x - (-y)) != (x + y)),
            ('x + (-y) == x - y', (x + (-y)) != (x - y)),
            ('(-y) + x == x - y', ((-y) + x) != (x - y)),
            ('(-x) - (-y) == y - x', ((-x) - (-y)) != (y - x)),
            ('-(x - y) == y - x', (-(x - y)) != (y - x)),
        ]
        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Negative control (SAT): IEEE-754 FP32 (+0.0f - x) != (-x) in bits at x = +0.0f!
        pos0_bits = z3.BitVecVal(0x00000000, 32)
        fpos0 = z3.fpBVToFP(pos0_bits, z3.Float32())
        fx = z3.fpBVToFP(x, z3.Float32())
        sub_bits = z3.fpToIEEEBV(z3.fpSub(z3.RNE(), fpos0, fx))
        neg_bits = z3.fpToIEEEBV(z3.fpNeg(fx))
        s_ce = z3.Solver()
        s_ce.add(x == pos0_bits, sub_bits != neg_bits)
        self._assert_sat(s_ce, 'FP32 (+0.0f - +0.0f) == +0.0f != -(+0.0f) == -0.0f')

    def test_rule3_shift_pair_and_shift_mask_folding(self):
        x, mask = z3.BitVecs('x mask', 32)
        z0 = z3.BitVecVal(0, 32)
        all_ones = z3.BitVecVal(0xFFFFFFFF, 32)

        for c in range(1, 32):
            sh = z3.BitVecVal(c, 32)
            mask_lo = z3.BitVecVal(0xFFFFFFFF >> c, 32)
            mask_hi = z3.BitVecVal((0xFFFFFFFF << c) & 0xFFFFFFFF, 32)

            cases = [
                # ShiftRightU32(ShiftLeft(x, c), c) == x & (0xFFFFFFFF >> c)
                (f'(x << {c}) >>u {c} == x & (0xFFFFFFFF >> {c})',
                 [z3.LShR(x << sh, sh) != (x & mask_lo)]),
                # ShiftLeft(BitwiseAnd(x, mask), c) -> 0 when (mask << c) == 0
                (f'((mask << {c}) == 0) => ((x & mask) << {c}) == 0',
                 [(mask << sh) == z0, ((x & mask) << sh) != z0]),
                # ShiftLeft(BitwiseAnd(x, mask), c) -> x << c when (mask | ~(0xFFFFFFFF >> c)) == 0xFFFFFFFF
                (f'((mask | ~(0xFFFFFFFF >> {c})) == ~0) => ((x & mask) << {c}) == (x << {c})',
                 [(mask | ~mask_lo) == all_ones, ((x & mask) << sh) != (x << sh)]),
                # ShiftRightU32(BitwiseAnd(x, mask), c) -> 0 when (mask >>u c) == 0
                (f'((mask >>u {c}) == 0) => ((x & mask) >>u {c}) == 0',
                 [z3.LShR(mask, sh) == z0, z3.LShR(x & mask, sh) != z0]),
                # ShiftRightU32(BitwiseAnd(x, mask), c) -> x >>u c when (mask | ~(0xFFFFFFFF << c)) == 0xFFFFFFFF
                (f'((mask | ~(0xFFFFFFFF << {c})) == ~0) => ((x & mask) >>u {c}) == (x >>u {c})',
                 [(mask | ~mask_hi) == all_ones, z3.LShR(x & mask, sh) != z3.LShR(x, sh)]),
                # BitwiseAnd(ShiftLeft(x, c), mask) -> 0 when ((0xFFFFFFFF << c) & mask) == 0
                (f'(((0xFFFFFFFF << {c}) & mask) == 0) => ((x << {c}) & mask) == 0',
                 [(mask_hi & mask) == z0, ((x << sh) & mask) != z0]),
                # BitwiseAnd(ShiftLeft(x, c), mask) -> x << c when ((0xFFFFFFFF << c) & ~mask) == 0
                (f'(((0xFFFFFFFF << {c}) & ~mask) == 0) => ((x << {c}) & mask) == (x << {c})',
                 [(mask_hi & ~mask) == z0, ((x << sh) & mask) != (x << sh)]),
                # BitwiseAnd(ShiftRightU32(x, c), mask) -> 0 when ((0xFFFFFFFF >> c) & mask) == 0
                (f'(((0xFFFFFFFF >> {c}) & mask) == 0) => ((x >>u {c}) & mask) == 0',
                 [(mask_lo & mask) == z0, (z3.LShR(x, sh) & mask) != z0]),
                # BitwiseAnd(ShiftRightU32(x, c), mask) -> x >>u c when ((0xFFFFFFFF >> c) & ~mask) == 0
                (f'(((0xFFFFFFFF >> {c}) & ~mask) == 0) => ((x >>u {c}) & mask) == (x >>u {c})',
                 [(mask_lo & ~mask) == z0, (z3.LShR(x, sh) & mask) != z3.LShR(x, sh)]),
            ]
            for label, constraints in cases:
                s = z3.Solver()
                for cn in constraints:
                    s.add(cn)
                self._assert_unsat(s, label)

    def test_rule4_bitfield_extract_and_insert(self):
        x, base, ins = z3.BitVecs('x base ins', 32)
        z0 = z3.BitVecVal(0, 32)

        # count == 0 for all valid offsets 0..32
        for offset in range(0, 33):
            for label, cond in [
                (f'BFE_U(x, {offset}, 0) == 0', self._bfe_u(x, offset, 0) != z0),
                (f'BFE_S(x, {offset}, 0) == 0', self._bfe_s(x, offset, 0) != z0),
                (f'BFI(base, ins, {offset}, 0) == base', self._bfi(base, ins, offset, 0) != base),
            ]:
                s = z3.Solver()
                s.add(cond)
                self._assert_unsat(s, label)

        # offset == 0, count == 32
        for label, cond in [
            ('BFE_U(x, 0, 32) == x', self._bfe_u(x, 0, 32) != x),
            ('BFE_S(x, 0, 32) == x', self._bfe_s(x, 0, 32) != x),
            ('BFI(base, ins, 0, 32) == ins', self._bfi(base, ins, 0, 32) != ins),
        ]:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # BFE_U(x, 0, count) == x & ((1 << count) - 1) for 1 <= count <= 31
        for count in range(1, 32):
            m = z3.BitVecVal((1 << count) - 1, 32)
            s = z3.Solver()
            s.add(self._bfe_u(x, 0, count) != (x & m))
            self._assert_unsat(s, f'BFE_U(x, 0, {count}) == x & ((1 << {count}) - 1)')

        # BFE_U/S(x, offset, 32 - offset) == x >>u/>>s offset for 1 <= offset <= 31
        for offset in range(1, 32):
            sh = z3.BitVecVal(offset, 32)
            s_u = z3.Solver()
            s_u.add(self._bfe_u(x, offset, 32 - offset) != z3.LShR(x, sh))
            self._assert_unsat(s_u, f'BFE_U(x, {offset}, {32 - offset}) == x >>u {offset}')

            s_s = z3.Solver()
            s_s.add(self._bfe_s(x, offset, 32 - offset) != (x >> sh))
            self._assert_unsat(s_s, f'BFE_S(x, {offset}, {32 - offset}) == x >>s {offset}')

    def test_rule5_clamp_minmax_and_integer_abs_with_intmin_counterexample(self):
        x, lo, hi, c1, c2 = z3.BitVecs('x lo hi c1 c2', 32)
        z0 = z3.BitVecVal(0, 32)
        u_max = z3.BitVecVal(0xFFFFFFFF, 32)
        s_min = z3.BitVecVal(-2147483648, 32)
        s_max = z3.BitVecVal(2147483647, 32)

        checks = [
            # Clamp (signed)
            ('SClamp(x, lo, lo) == lo', [self._sclamp(x, lo, lo) != lo]),
            ('SClamp(x, INT_MIN, INT_MAX) == x', [self._sclamp(x, s_min, s_max) != x]),
            ('SClamp(x, INT_MIN, hi) == SMin(x, hi)', [self._sclamp(x, s_min, hi) != self._smin(x, hi)]),
            ('SClamp(x, lo, INT_MAX) == SMax(x, lo)', [self._sclamp(x, lo, s_max) != self._smax(x, lo)]),
            # ClampU32 (unsigned)
            ('UClamp(x, lo, lo) == lo', [self._uclamp(x, lo, lo) != lo]),
            ('UClamp(x, 0, UINT_MAX) == x', [self._uclamp(x, z0, u_max) != x]),
            ('UClamp(x, 0, hi) == UMin(x, hi)', [self._uclamp(x, z0, hi) != self._umin(x, hi)]),
            ('UClamp(x, lo, UINT_MAX) == UMax(x, lo)', [self._uclamp(x, lo, u_max) != self._umax(x, lo)]),
            # Nested same-op constant Minimum*/Maximum*
            ('SMin(SMin(x, c1), c2) == SMin(x, SMin(c1, c2))',
             [self._smin(self._smin(x, c1), c2) != self._smin(x, self._smin(c1, c2))]),
            ('SMax(SMax(x, c1), c2) == SMax(x, SMax(c1, c2))',
             [self._smax(self._smax(x, c1), c2) != self._smax(x, self._smax(c1, c2))]),
            ('UMin(UMin(x, c1), c2) == UMin(x, UMin(c1, c2))',
             [self._umin(self._umin(x, c1), c2) != self._umin(x, self._umin(c1, c2))]),
            ('UMax(UMax(x, c1), c2) == UMax(x, UMax(c1, c2))',
             [self._umax(self._umax(x, c1), c2) != self._umax(x, self._umax(c1, c2))]),
            # Inverted-bound collapse
            ('(c1 >=s c2) => SMin(SMax(x, c1), c2) == c2',
             [c1 >= c2, self._smin(self._smax(x, c1), c2) != c2]),
            ('(c1 <=s c2) => SMax(SMin(x, c1), c2) == c2',
             [c1 <= c2, self._smax(self._smin(x, c1), c2) != c2]),
            ('(c1 >=u c2) => UMin(UMax(x, c1), c2) == c2',
             [z3.UGE(c1, c2), self._umin(self._umax(x, c1), c2) != c2]),
            ('(c1 <=u c2) => UMax(UMin(x, c1), c2) == c2',
             [z3.ULE(c1, c2), self._umax(self._umin(x, c1), c2) != c2]),
            # Integer SAbs identities (including INT32_MIN = 0x80000000)
            ('SAbs(-x) == SAbs(x)', [self._sabs(-x) != self._sabs(x)]),
            ('SAbs(SAbs(x)) == SAbs(x)', [self._sabs(self._sabs(x)) != self._sabs(x)]),
        ]
        for label, constraints in checks:
            s = z3.Solver()
            for cn in constraints:
                s.add(cn)
            self._assert_unsat(s, label)

        # Negative control (SAT): SMax(SAbs(x), 0) != SAbs(x) at x = INT32_MIN (0x80000000)!
        s_ce = z3.Solver()
        s_ce.add(self._smax(self._sabs(x), z0) != self._sabs(x))
        self._assert_sat(s_ce, 'SMax(SAbs(x), 0) != SAbs(x) at INT32_MIN (0x80000000)')
        self.assertEqual(s_ce.model().eval(x).as_long(), 0x80000000)


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class IntegerArithmeticTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_spirv_val()
        with tempfile.TemporaryDirectory(prefix='w33_int_') as d:
            work = Path(d)
            (work / 'k.bin').write_bytes(code_bytes)
            job = dict(
                key='k', stage='cs', code=str(work / 'k.bin'),
                tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], debug=True, shared=0x1000,
            )
            if arch:
                job['arch'] = arch
            (work / 'jobs.json').write_text(json.dumps([job]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            spv_path = work / 'k.spv'
            self.assertTrue(spv_path.exists(), r.stdout + r.stderr)
            spv_bytes = spv_path.read_bytes()
            if sv:
                vr = subprocess.run([sv, '--target-env', 'vulkan1.2', str(spv_path)], capture_output=True, text=True)
                self.assertEqual(vr.returncode, 0, f'spirv-val failed:\n{vr.stdout}\n{vr.stderr}')
            import dmsh_geometry
            dmsh_geometry.flatten_sets(spv_path)
            r = subprocess.run(
                [sc, '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(spv_path)],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            return inspect_spv(spv_bytes), r.stdout

    def translate_sm53(self, *body):
        raw = sm53_code(m_s2r(1, SR_TID_X), m_s2r(2, SR_TID_Y), m_s2r(3, SR_TID_X), *body, m_sts(3, 8), EXIT)
        return self._translate_raw(raw, arch=None)

    def translate_sm86(self, *body):
        raw = sm86_code(a_s2r(1, SR_TID_X), a_s2r(2, SR_TID_Y), a_s2r(3, SR_TID_X), *body, a_sts(3, 8), a_exit())
        return self._translate_raw(raw, arch='sm86')

    # --- 1. Rule 1: Multiply power-of-2 -> SHL, multiply by -1 -> SNegate, chained (x*3)*5 -> x*15 ---

    def test_sm53_multiply_strength_reduction_and_chain(self):
        # x * 8 -> x << 3 (0 OpIMul, 1 OpShiftLeftLogical)
        info, msl = self.translate_sm53(m_imul_i(3, 1, 8))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl)

        # x * -1 -> -x (0 OpIMul, 1 OpSNegate)
        info, msl = self.translate_sm53(m_imul_i(3, 1, -1))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SNEGATE, 0), 1, msl)

        # (x * 3) * 5 -> x * 15 (1 OpIMul)
        info, msl = self.translate_sm53(m_imul_i(4, 1, 3), m_imul_i(3, 4, 5))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 1, msl)

    def test_sm86_multiply_strength_reduction_and_chain(self):
        # x * 8 -> x << 3 (0 OpIMul, 1 OpShiftLeftLogical)
        info, msl = self.translate_sm86(a_imad_i(3, 1, 8, RZ))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl)

        # x * -1 -> -x (0 OpIMul, 1 OpSNegate)
        info, msl = self.translate_sm86(a_imad_i(3, 1, -1, RZ))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SNEGATE, 0), 1, msl)

        # (x * 3) * 5 -> x * 15 (1 OpIMul)
        info, msl = self.translate_sm86(a_imad_i(4, 1, 3, RZ), a_imad_i(3, 4, 5, RZ))
        self.assertEqual(info['fn_counts'].get(OP_IMUL, 0), 1, msl)

    # --- 2. Rule 2: Additive cancellation (x + y) - y -> x and 0 - x -> -x ---

    def test_sm53_additive_cancellation_and_sub_zero(self):
        # (R1 + R2) - R2 -> R1 (0 OpIAdd, 0 OpISub)
        info, msl = self.translate_sm53(
            m_iadd_r(4, 1, 2),
            m_iadd_r(3, 4, 2, avg_mode=1),
        )
        self.assertEqual(info['fn_counts'].get(OP_IADD, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_ISUB, 0), 0, msl)

        # (R1 - R1) - R2 -> 0 - R2 -> -R2 (0 OpIAdd, 0 OpISub, 1 OpSNegate)
        info, msl = self.translate_sm53(
            m_iadd_r(4, 1, 1, avg_mode=1),
            m_iadd_r(3, 4, 2, avg_mode=1),
        )
        self.assertEqual(info['fn_counts'].get(OP_IADD, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_ISUB, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SNEGATE, 0), 1, msl)

    def test_sm86_additive_cancellation_and_sub_zero(self):
        # (R1 + R2) - R2 -> R1 (0 OpIAdd, 0 OpISub)
        info, msl = self.translate_sm86(
            a_iadd3_r(4, 1, 2),
            a_imad_i(3, 4, 1, 2, neg_c=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_IADD, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_ISUB, 0), 0, msl)

        # (R1 - R1) - R2 -> 0 - R2 -> -R2 (0 OpIAdd, 0 OpISub, 1 OpSNegate)
        info, msl = self.translate_sm86(
            a_imad_i(4, 1, 1, 1, neg_c=True),
            a_imad_i(3, 4, 1, 2, neg_c=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_IADD, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_ISUB, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SNEGATE, 0), 1, msl)

    # --- 3. Rule 3: Shift-pair zero-extend (x << 16) >>u 16 -> x & 0xFFFF and dead pre-mask (x & 0xFFFF) << 16 -> x << 16 ---

    def test_sm53_shift_pair_and_dead_premask(self):
        # (R1 << 16) >>u 16 -> R1 & 0xFFFF
        info, msl = self.translate_sm53(
            m_shl_i(4, 1, 16),
            m_shr_i(3, 4, 16, signed=False),
        )
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl)

        # (R1 & 0xFFFF) << 16 -> R1 << 16
        info, msl = self.translate_sm53(
            m_lop_i(4, 1, 0xFFFF, 0),
            m_shl_i(3, 4, 16),
        )
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl)

    def test_sm86_shift_pair_and_dead_premask(self):
        # (R1 << 16) >>u 16 -> R1 & 0xFFFF
        info, msl = self.translate_sm86(
            a_shf_i(4, 1, 16, RZ, right=False, high=False, signed=False, wrap=True),
            a_shf_i(3, RZ, 16, 4, right=True, high=True, signed=False, wrap=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl)

        # (R1 & 0xFFFF) << 16 -> R1 << 16
        info, msl = self.translate_sm86(
            a_lop3_i(4, 1, 0xFFFF, RZ, 0xc0),
            a_shf_i(3, 4, 16, RZ, right=False, high=False, signed=False, wrap=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl)

    # --- 4. Rule 4: BFE.U32 offset=0 -> BitwiseAnd, offset+count==32 -> ShiftRightLogical ---

    def test_sm53_bfe_u32_reductions(self):
        # BFE.U32(R1, 0, 8) -> R1 & 0xFF (0 OpBitFieldUExtract, 1 OpBitwiseAnd)
        info, msl = self.translate_sm53(m_bfe_i(3, 1, 0, 8, signed=False))
        self.assertEqual(info['fn_counts'].get(OP_BITFIELD_UEXTRACT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl)

        # BFE.U32(R1, 16, 16) -> R1 >>u 16 (0 OpBitFieldUExtract, 1 OpShiftRightLogical)
        info, msl = self.translate_sm53(m_bfe_i(3, 1, 16, 16, signed=False))
        self.assertEqual(info['fn_counts'].get(OP_BITFIELD_UEXTRACT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 1, msl)

    def test_sm86_bfe_u32_reductions(self):
        # SGXT.U32(R1, 8) -> BFE.U32(R1, 0, 8) -> R1 & 0xFF (0 OpBitFieldUExtract, 1 OpBitwiseAnd)
        info, msl = self.translate_sm86(a_sgxt_i(3, 1, 8, signed=False, wrap=False))
        self.assertEqual(info['fn_counts'].get(OP_BITFIELD_UEXTRACT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl)

        # IDP.2A.LO.U16.U8(R1, 0x0100, RZ) -> BFE.U32(R1, 16, 16) -> R1 >>u 16
        info, msl = self.translate_sm86(a_idp_i(3, 1, 0x00000100, RZ, two=True, signed_a=False, signed_b=False))
        self.assertEqual(info['fn_counts'].get(OP_BITFIELD_UEXTRACT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 1, msl)

    # --- 5. Rule 5: Nested IMNMX constant fold & inverted clamp collapse ---

    def test_sm53_nested_imnmx_and_inverted_clamp(self):
        # min(min(R1, 100), 10) -> min(R1, 10) (1 GLSL_SMIN)
        info, msl = self.translate_sm53(
            m_imnmx_i(4, 1, 100, signed=True, p_src=PT, p_inv=False),
            m_imnmx_i(3, 4, 10, signed=True, p_src=PT, p_inv=False),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_SMIN, 0), 1, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SMAX, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SCLAMP, 0), 0, msl)

        # min(max(R1, 100), 10) -> 10 (0 GLSL_SMIN, 0 GLSL_SMAX, 0 GLSL_SCLAMP)
        info, msl = self.translate_sm53(
            m_imnmx_i(4, 1, 100, signed=True, p_src=PT, p_inv=True),
            m_imnmx_i(3, 4, 10, signed=True, p_src=PT, p_inv=False),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_SMIN, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SMAX, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SCLAMP, 0), 0, msl)

    def test_sm86_nested_imnmx_and_inverted_clamp(self):
        # min(min(R1, 100), 10) -> min(R1, 10) (1 GLSL_SMIN)
        info, msl = self.translate_sm86(
            a_imnmx_i(4, 1, 100, signed=True, p_src=PT, p_inv=False),
            a_imnmx_i(3, 4, 10, signed=True, p_src=PT, p_inv=False),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_SMIN, 0), 1, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SMAX, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SCLAMP, 0), 0, msl)

        # min(max(R1, 100), 10) -> 10 (0 GLSL_SMIN, 0 GLSL_SMAX, 0 GLSL_SCLAMP)
        info, msl = self.translate_sm86(
            a_imnmx_i(4, 1, 100, signed=True, p_src=PT, p_inv=True),
            a_imnmx_i(3, 4, 10, signed=True, p_src=PT, p_inv=False),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_SMIN, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SMAX, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SCLAMP, 0), 0, msl)

    # --- 6. bit0_mask preservation (sm53 + sm86) ---

    def test_sm53_bit0_mask_preserved(self):
        info, msl = self.translate_sm53(
            m_lop_i(4, 1, 1, 0),
            m_sts(4, 16),
            m_isetp_r(4, RZ, NE, p_dst=0),
            m_sel_i(3, RZ, -1, p_src=0, p_inv=True),
            m_sts(3, 20),
            m_sel_r(5, 1, 2, p_src=0),
            m_sts(5, 12),
        )
        self.assertEqual(info['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertIn('? (-1) : 0;', msl)
        rewritten = dmsh_rewrite.bit0_mask(msl)
        self.assertIn('// bit 0 as a mask (bit0_mask)', rewritten)

    def test_sm86_bit0_mask_preserved(self):
        info, msl = self.translate_sm86(
            a_lop3_i(4, 1, 1, RZ, 0xc0),
            a_sts(4, 16),
            a_isetp_r(4, RZ, NE, p_dst=0),
            a_sel_i(3, RZ, -1, p_src=0, p_inv=True),
            a_sts(3, 20),
            a_sel_r(5, 1, 2, p_src=0),
            a_sts(5, 12),
        )
        self.assertEqual(info['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertIn('? (-1) : 0;', msl)
        rewritten = dmsh_rewrite.bit0_mask(msl)
        self.assertIn('// bit 0 as a mask (bit0_mask)', rewritten)


if __name__ == '__main__':
    unittest.main()
