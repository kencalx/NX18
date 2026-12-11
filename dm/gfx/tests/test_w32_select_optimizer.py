#!/usr/bin/env python3
"""Wave 32 Track 3 (W32-3): Z3-proven Post-SSA ComparisonSelectOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed):
   - Rule 1: Integer Min/Max idiom recognition (all 8 signed/unsigned relational compares x
     both arm orders -> SMin / UMin / SMax / UMax), plus FP32 NaN/-0.0f SAT counterexamples.
   - Rule 1b: Constant-bounded integer Clamp recognition (Min(Max(x, c_lo), c_hi) and
     Max(Min(x, c_hi), c_lo) -> SClamp / UClamp when c_lo <= c_hi, equal-bounds collapse
     c_lo == c_hi -> c_lo, plus SAT counterexample when c_lo > c_hi).
   - Rule 2: Integer equality-pinned Select collapse ((a == b) ? a : b -> b,
     (a != b) ? a : b -> a, constant-arm substitution), plus FP32 -0.0f == +0.0f SAT counterexample.
   - Rule 3: Single-use integer LogicalNot/BitwiseNot(ICmp(a, b)) -> InvICmp(a, b) for all 10
     integer comparisons, plus FP32 NaN SAT counterexample.
   - Rule 4: All 16 tautological & single-point boundary integer range comparisons (U32 & S32,
     both x op c and flipped c op x).
   - Rule 5: Signed integer Abs idiom (Select(x < 0, -x, x) -> SAbs(x), including INT32_MIN =
     0x80000000 and Ampere ~x + 1 negation, plus FP32 -0.0f/NaN SAT counterexample) and
     single-use cross-condition Select merge (Select(c1, a, Select(c2, a, b)) -> Select(c1 || c2, a, b)
     and Select(c1, Select(c2, a, b), b) -> Select(c1 && c2, a, b)).
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering both sm53 and sm86):
   - ISETP.LT + SEL -> GLSL.std.450 SMin / UMin / SMax / UMax (0 OpSelect)
   - Nested ISETP + SEL clamp [10, 100] -> GLSL.std.450 SClamp / UClamp (0 OpSelect)
   - Integer ISETP.LT x, 0 + INEG + SEL -> GLSL.std.450 SAbs (0 OpSelect)
   - Integer ISETP.EQ x, y + SEL(x, y) -> copy elimination (0 OpSelect)
   - Single-use negated integer comparison -> inverted comparison (0 OpLogicalNot)
   - Unsigned boundary ISETP.GE.U32 x, 0 tautology -> folded constant (0 OpUGreaterThanEqual, 0 OpSelect)
   - Cross-condition Select(c1, a, Select(c2, a, b)) -> 1 OpSelect + OpLogicalOr (and && dual)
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
OP_LOGICAL_OR = 166
OP_LOGICAL_AND = 167
OP_LOGICAL_NOT = 168
OP_SELECT = 169
OP_IEQUAL = 170
OP_INOTEQUAL = 171
OP_UGREATER_THAN = 172
OP_SGREATER_THAN = 173
OP_UGREATER_THAN_EQUAL = 174
OP_SGREATER_THAN_EQUAL = 175
OP_ULESS_THAN = 176
OP_SLESS_THAN = 177
OP_ULESS_THAN_EQUAL = 178
OP_SLESS_THAN_EQUAL = 179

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


def m_lop_r(rd, a, b, lop_code, neg_a=False, neg_b=False):
    # lop_code: 0=AND, 1=OR, 2=XOR, 3=PASS_B
    return _op(0x5c4, 52, rd=rd, a=a, b=b) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_lop_i(rd, a, imm, lop_code, neg_a=False, neg_b=False):
    return _op(0x384, 52, rd=rd, a=a) | _imm20(imm) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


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


def m_isetp_i(a, imm, cmp_code, signed=True, p_dst=0, p_dst2=PT, p_in=PT, bop=0):
    return (
        _op(0x366, 52, a=a)
        | _imm20(imm)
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
    # Form-1 IADD3 (0x210): neg_a at bit 72 (hi bit 8), neg_b at bit 63 (lo bit 63),
    # pred out PT(7) at bits 81..83 & 84..86, pred in !PT at 87..90.
    lo = 0x210 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32) | (int(neg_b) << 63)
    hi = (rc & 0xFF) | (int(neg_a) << 8) | (0x7FFE << 13)
    return _a_raw(lo, hi)


def a_lop3_r(rd, ra, rb, rc, lut):
    # Form-1 LOP3.LUT (0x212): lut=72..79, pd=PT(7) at 81..83, p=!PT at 87..90
    lo = 0x212 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | ((lut & 0xFF) << 8) | (0x078E << 16)
    return _a_raw(lo, hi)


def a_lop3_i(rd, ra, imm32, rc, lut):
    # Form-4 LOP3.LUT (0x812): Imm32=32..63, lut=72..79
    lo = 0x812 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | ((lut & 0xFF) << 8) | (0x078E << 16)
    return _a_raw(lo, hi)


def a_isetp_r(ra, rb, cmp_code, signed=True, p_dst=0, p_dst2=PT, p_in=PT, p_in_inv=False, bop=0):
    # Form-1 ISETP (0x20c): signed=73(hi 9), bop=74..75(hi 10..11), cmp=76..78(hi 12..14),
    # pd0=81..83(hi 17..19), pd1=84..86(hi 20..22), pin=87..89(hi 23..25), pin_inv=90(hi 26).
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


def a_isetp_i(ra, imm32, cmp_code, signed=True, p_dst=0, p_dst2=PT, p_in=PT, p_in_inv=False, bop=0):
    # Form-4 ISETP (0x80c): Imm32=32..63
    lo = 0x80c | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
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
    # Form-1 SEL (0x207): p_src=87..89(hi 23..25), p_inv=90(hi 26)
    lo = 0x207 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_sel_i(rd, ra, imm32, p_src=0, p_inv=False):
    # Form-4 SEL (0x807): Imm32=32..63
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
# Part 1: Formal Z3 SMT Proofs (32-bit BitVec & IEEE-754 Float32 counterexamples)
# ==============================================================================

@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class ComparisonSelectZ3Proofs(unittest.TestCase):
    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def _assert_sat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.sat, f'{msg}: expected counterexample (SAT), got {res}')

    @staticmethod
    def _bool_of(x):
        return x != z3.BitVecVal(0, 32)

    @staticmethod
    def _from_bool(p):
        return z3.If(p, z3.BitVecVal(-1, 32), z3.BitVecVal(0, 32))

    def _lnot(self, x):
        return self._from_bool(z3.Not(self._bool_of(x)))

    def _sel(self, c, a, b):
        return z3.If(self._bool_of(c), a, b)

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
        # GLSL.std.450 SAbs(x): x if x >= 0 else -x (two's-complement wrap at INT32_MIN)
        return z3.If(x < z3.BitVecVal(0, 32), -x, x)

    def test_rule1_integer_minmax_idioms_and_fp32_counterexample(self):
        a, b = z3.BitVecs('a b', 32)

        # All 8 integer relational comparisons x 2 arm orders = 16 exact identities
        checks = [
            ('(a <s b) ? a : b == smin(a, b)', z3.If(a < b, a, b) != self._smin(a, b)),
            ('(a <=s b) ? a : b == smin(a, b)', z3.If(a <= b, a, b) != self._smin(a, b)),
            ('(a >s b) ? b : a == smin(a, b)', z3.If(a > b, b, a) != self._smin(a, b)),
            ('(a >=s b) ? b : a == smin(a, b)', z3.If(a >= b, b, a) != self._smin(a, b)),
            ('(a <s b) ? b : a == smax(a, b)', z3.If(a < b, b, a) != self._smax(a, b)),
            ('(a <=s b) ? b : a == smax(a, b)', z3.If(a <= b, b, a) != self._smax(a, b)),
            ('(a >s b) ? a : b == smax(a, b)', z3.If(a > b, a, b) != self._smax(a, b)),
            ('(a >=s b) ? a : b == smax(a, b)', z3.If(a >= b, a, b) != self._smax(a, b)),
            ('(a <u b) ? a : b == umin(a, b)', z3.If(z3.ULT(a, b), a, b) != self._umin(a, b)),
            ('(a <=u b) ? a : b == umin(a, b)', z3.If(z3.ULE(a, b), a, b) != self._umin(a, b)),
            ('(a >u b) ? b : a == umin(a, b)', z3.If(z3.UGT(a, b), b, a) != self._umin(a, b)),
            ('(a >=u b) ? b : a == umin(a, b)', z3.If(z3.UGE(a, b), b, a) != self._umin(a, b)),
            ('(a <u b) ? b : a == umax(a, b)', z3.If(z3.ULT(a, b), b, a) != self._umax(a, b)),
            ('(a <=u b) ? b : a == umax(a, b)', z3.If(z3.ULE(a, b), b, a) != self._umax(a, b)),
            ('(a >u b) ? a : b == umax(a, b)', z3.If(z3.UGT(a, b), a, b) != self._umax(a, b)),
            ('(a >=u b) ? a : b == umax(a, b)', z3.If(z3.UGE(a, b), a, b) != self._umax(a, b)),
        ]
        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Counterexample: FP32 (a < b) ? a : b != FMin(a, b) when b is NaN (select returns NaN, FMin returns a!)
        fa = z3.fpBVToFP(a, z3.Float32())
        fb = z3.fpBVToFP(b, z3.Float32())
        sel_fp = z3.If(z3.fpLT(fa, fb), fa, fb)
        fmin_fp = z3.fpMin(fa, fb)
        s_ce = z3.Solver()
        s_ce.add(z3.Not(z3.fpIsNaN(fa)), z3.fpIsNaN(fb), z3.Not(z3.fpEQ(sel_fp, fmin_fp)))
        self._assert_sat(s_ce, 'FP32 (a < b) ? a : b differs from FMin(a, b) on NaN')

        # Counterexample: FP32 (-0.0f < +0.0f) is false so select picks +0.0f while (a <= b) picks -0.0f (bit-different!)
        neg0 = z3.BitVecVal(0x80000000, 32)
        pos0 = z3.BitVecVal(0x00000000, 32)
        fneg0 = z3.fpBVToFP(neg0, z3.Float32())
        fpos0 = z3.fpBVToFP(pos0, z3.Float32())
        s_ce0 = z3.Solver()
        s_ce0.add(z3.If(z3.fpLT(fneg0, fpos0), neg0, pos0) != z3.If(z3.fpLEQ(fneg0, fpos0), neg0, pos0))
        self._assert_sat(s_ce0, 'FP32 < vs <= select differs on (-0.0f, +0.0f) bit pattern')

    def test_rule1b_integer_clamp_and_inverted_bounds_counterexample(self):
        x, c_lo, c_hi = z3.BitVecs('x c_lo c_hi', 32)

        # Signed Clamp when c_lo <=s c_hi (both nesting orders) + equal-bounds collapse
        for label, constraints in [
            ('smin(smax(x, c_lo), c_hi) == sclamp(x, c_lo, c_hi)',
             [c_lo <= c_hi, self._smin(self._smax(x, c_lo), c_hi) != self._sclamp(x, c_lo, c_hi)]),
            ('smax(smin(x, c_hi), c_lo) == sclamp(x, c_lo, c_hi)',
             [c_lo <= c_hi, self._smax(self._smin(x, c_hi), c_lo) != self._sclamp(x, c_lo, c_hi)]),
            ('smin(smax(x, c), c) == c',
             [c_lo == c_hi, self._smin(self._smax(x, c_lo), c_hi) != c_lo]),
            ('smax(smin(x, c), c) == c',
             [c_lo == c_hi, self._smax(self._smin(x, c_hi), c_lo) != c_lo]),
            # Unsigned ClampU32 when c_lo <=u c_hi (both nesting orders) + equal-bounds collapse
            ('umin(umax(x, c_lo), c_hi) == uclamp(x, c_lo, c_hi)',
             [z3.ULE(c_lo, c_hi), self._umin(self._umax(x, c_lo), c_hi) != self._uclamp(x, c_lo, c_hi)]),
            ('umax(umin(x, c_hi), c_lo) == uclamp(x, c_lo, c_hi)',
             [z3.ULE(c_lo, c_hi), self._umax(self._umin(x, c_hi), c_lo) != self._uclamp(x, c_lo, c_hi)]),
            ('umin(umax(x, c), c) == c',
             [c_lo == c_hi, self._umin(self._umax(x, c_lo), c_hi) != c_lo]),
            ('umax(umin(x, c), c) == c',
             [c_lo == c_hi, self._umax(self._umin(x, c_hi), c_lo) != c_lo]),
        ]:
            s = z3.Solver()
            for cn in constraints:
                s.add(cn)
            self._assert_unsat(s, label)

        # Counterexamples when c_lo > c_hi: Min(Max(x, c_lo), c_hi) != Max(Min(x, c_hi), c_lo) (and SPIR-V Clamp is UB!)
        s_ce_s = z3.Solver()
        s_ce_s.add(c_lo > c_hi, self._smin(self._smax(x, c_lo), c_hi) != self._smax(self._smin(x, c_hi), c_lo))
        self._assert_sat(s_ce_s, 'Signed Min(Max(x, c_lo), c_hi) != Max(Min(x, c_hi), c_lo) when c_lo >s c_hi')

        s_ce_u = z3.Solver()
        s_ce_u.add(z3.UGT(c_lo, c_hi), self._umin(self._umax(x, c_lo), c_hi) != self._umax(self._umin(x, c_hi), c_lo))
        self._assert_sat(s_ce_u, 'Unsigned Min(Max(x, c_lo), c_hi) != Max(Min(x, c_hi), c_lo) when c_lo >u c_hi')

    def test_rule2_equality_pinned_select_and_fp32_signed_zero_counterexample(self):
        a, b, x, y, k = z3.BitVecs('a b x y k', 32)

        checks = [
            ('(a == b) ? a : b == b', z3.If(a == b, a, b) != b),
            ('(a == b) ? b : a == a', z3.If(a == b, b, a) != a),
            ('(a != b) ? a : b == a', z3.If(a != b, a, b) != a),
            ('(a != b) ? b : a == b', z3.If(a != b, b, a) != b),
            ('(x == k) ? x : y == (x == k) ? k : y', z3.If(x == k, x, y) != z3.If(x == k, k, y)),
            ('(k == x) ? x : y == (k == x) ? k : y', z3.If(k == x, x, y) != z3.If(k == x, k, y)),
            ('(x != k) ? y : x == (x != k) ? y : k', z3.If(x != k, y, x) != z3.If(x != k, y, k)),
            ('(k != x) ? y : x == (k != x) ? y : k', z3.If(k != x, y, x) != z3.If(k != x, y, k)),
        ]
        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Counterexample: FP32 (-0.0f == +0.0f) is TRUE, so (a == b) ? a : b returns -0.0f != +0.0f in bits!
        fa = z3.fpBVToFP(a, z3.Float32())
        fb = z3.fpBVToFP(b, z3.Float32())
        s_ce = z3.Solver()
        s_ce.add(z3.If(z3.fpEQ(fa, fb), a, b) != b)
        self._assert_sat(s_ce, 'FP32 (a == b) ? a : b != b in bits on (-0.0f, +0.0f)')

        s_ce2 = z3.Solver()
        pos0 = z3.BitVecVal(0x00000000, 32)
        fpos0 = z3.fpBVToFP(pos0, z3.Float32())
        fx = z3.fpBVToFP(x, z3.Float32())
        s_ce2.add(z3.If(z3.fpEQ(fx, fpos0), x, y) != z3.If(z3.fpEQ(fx, fpos0), pos0, y))
        self._assert_sat(s_ce2, 'FP32 (x == +0.0f) ? x : y != (x == +0.0f) ? +0.0f : y in bits on x = -0.0f')

    def test_rule3_integer_comparison_inversion_and_fp32_nan_counterexample(self):
        a, b = z3.BitVecs('a b', 32)

        pairs = [
            ('== <-> !=', a == b, a != b),
            ('!= <-> ==', a != b, a == b),
            ('<s <-> >=s', a < b, a >= b),
            ('>=s <-> <s', a >= b, a < b),
            ('>s <-> <=s', a > b, a <= b),
            ('<=s <-> >s', a <= b, a > b),
            ('<u <-> >=u', z3.ULT(a, b), z3.UGE(a, b)),
            ('>=u <-> <u', z3.UGE(a, b), z3.ULT(a, b)),
            ('>u <-> <=u', z3.UGT(a, b), z3.ULE(a, b)),
            ('<=u <-> >u', z3.ULE(a, b), z3.UGT(a, b)),
        ]
        for label, p, inv_p in pairs:
            cmp_bv = self._from_bool(p)
            inv_bv = self._from_bool(inv_p)
            s_lnot = z3.Solver()
            s_lnot.add(self._lnot(cmp_bv) != inv_bv)
            self._assert_unsat(s_lnot, f'LogicalNot({label})')

            s_bnot = z3.Solver()
            s_bnot.add((~cmp_bv) != inv_bv)
            self._assert_unsat(s_bnot, f'BitwiseNot({label})')

        # Counterexample: FP32 !(a < b) != (a >= b) when either operand is NaN!
        fa = z3.fpBVToFP(a, z3.Float32())
        fb = z3.fpBVToFP(b, z3.Float32())
        s_ce = z3.Solver()
        s_ce.add(z3.Not(z3.fpLT(fa, fb)) != z3.fpGEQ(fa, fb))
        self._assert_sat(s_ce, 'FP32 !(a < b) != (a >= b) on NaN')

    def test_rule4_boundary_integer_range_comparisons(self):
        x = z3.BitVec('x', 32)
        z0 = z3.BitVecVal(0, 32)
        m1 = z3.BitVecVal(-1, 32)
        smin_val = z3.BitVecVal(-2147483648, 32)
        smax_val = z3.BitVecVal(2147483647, 32)

        # All 16 laws (x op c) plus their 16 flipped forms (c op x) = 32 checks
        checks = [
            # Unsigned U32
            ('x <u 0 == false', self._from_bool(z3.ULT(x, z0)) != z0),
            ('0 >u x == false', self._from_bool(z3.UGT(z0, x)) != z0),
            ('x >=u 0 == true', self._from_bool(z3.UGE(x, z0)) != m1),
            ('0 <=u x == true', self._from_bool(z3.ULE(z0, x)) != m1),
            ('x >u -1 == false', self._from_bool(z3.UGT(x, m1)) != z0),
            ('-1 <u x == false', self._from_bool(z3.ULT(m1, x)) != z0),
            ('x <=u -1 == true', self._from_bool(z3.ULE(x, m1)) != m1),
            ('-1 >=u x == true', self._from_bool(z3.UGE(m1, x)) != m1),
            ('x <=u 0 == (x == 0)', self._from_bool(z3.ULE(x, z0)) != self._from_bool(x == z0)),
            ('0 >=u x == (x == 0)', self._from_bool(z3.UGE(z0, x)) != self._from_bool(x == z0)),
            ('x >u 0 == (x != 0)', self._from_bool(z3.UGT(x, z0)) != self._from_bool(x != z0)),
            ('0 <u x == (x != 0)', self._from_bool(z3.ULT(z0, x)) != self._from_bool(x != z0)),
            ('x >=u -1 == (x == -1)', self._from_bool(z3.UGE(x, m1)) != self._from_bool(x == m1)),
            ('-1 <=u x == (x == -1)', self._from_bool(z3.ULE(m1, x)) != self._from_bool(x == m1)),
            ('x <u -1 == (x != -1)', self._from_bool(z3.ULT(x, m1)) != self._from_bool(x != m1)),
            ('-1 >u x == (x != -1)', self._from_bool(z3.UGT(m1, x)) != self._from_bool(x != m1)),
            # Signed S32
            ('x <s INT_MIN == false', self._from_bool(x < smin_val) != z0),
            ('INT_MIN >s x == false', self._from_bool(smin_val > x) != z0),
            ('x >=s INT_MIN == true', self._from_bool(x >= smin_val) != m1),
            ('INT_MIN <=s x == true', self._from_bool(smin_val <= x) != m1),
            ('x >s INT_MAX == false', self._from_bool(x > smax_val) != z0),
            ('INT_MAX <s x == false', self._from_bool(smax_val < x) != z0),
            ('x <=s INT_MAX == true', self._from_bool(x <= smax_val) != m1),
            ('INT_MAX >=s x == true', self._from_bool(smax_val >= x) != m1),
            ('x <=s INT_MIN == (x == INT_MIN)', self._from_bool(x <= smin_val) != self._from_bool(x == smin_val)),
            ('INT_MIN >=s x == (x == INT_MIN)', self._from_bool(smin_val >= x) != self._from_bool(x == smin_val)),
            ('x >s INT_MIN == (x != INT_MIN)', self._from_bool(x > smin_val) != self._from_bool(x != smin_val)),
            ('INT_MIN <s x == (x != INT_MIN)', self._from_bool(smin_val < x) != self._from_bool(x != smin_val)),
            ('x >=s INT_MAX == (x == INT_MAX)', self._from_bool(x >= smax_val) != self._from_bool(x == smax_val)),
            ('INT_MAX <=s x == (x == INT_MAX)', self._from_bool(smax_val <= x) != self._from_bool(x == smax_val)),
            ('x <s INT_MAX == (x != INT_MAX)', self._from_bool(x < smax_val) != self._from_bool(x != smax_val)),
            ('INT_MAX >s x == (x != INT_MAX)', self._from_bool(smax_val > x) != self._from_bool(x != smax_val)),
        ]
        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

    def test_rule5_integer_abs_and_cross_condition_select_merge(self):
        x, c1, c2, a, b = z3.BitVecs('x c1 c2 a b', 32)
        z0 = z3.BitVecVal(0, 32)
        m1 = z3.BitVecVal(-1, 32)
        int_min = z3.BitVecVal(0x80000000, 32)

        # Rule 5a: Integer Abs across all 8 compare/order forms + Ampere (~x + 1) + INT32_MIN explicit check
        abs_checks = [
            ('(x <s 0) ? -x : x == sabs(x)', z3.If(x < z0, -x, x) != self._sabs(x)),
            ('(x <=s 0) ? -x : x == sabs(x)', z3.If(x <= z0, -x, x) != self._sabs(x)),
            ('(0 >s x) ? -x : x == sabs(x)', z3.If(z0 > x, -x, x) != self._sabs(x)),
            ('(0 >=s x) ? -x : x == sabs(x)', z3.If(z0 >= x, -x, x) != self._sabs(x)),
            ('(x >s 0) ? x : -x == sabs(x)', z3.If(x > z0, x, -x) != self._sabs(x)),
            ('(x >=s 0) ? x : -x == sabs(x)', z3.If(x >= z0, x, -x) != self._sabs(x)),
            ('(0 <s x) ? x : -x == sabs(x)', z3.If(z0 < x, x, -x) != self._sabs(x)),
            ('(0 <=s x) ? x : -x == sabs(x)', z3.If(z0 <= x, x, -x) != self._sabs(x)),
            ('~x + 1 == -x (Ampere IADD3)', (~x + z3.BitVecVal(1, 32)) != (-x)),
            ('0 - x == -x', (z0 - x) != (-x)),
            ('SAbs(INT32_MIN) == INT32_MIN == -INT32_MIN',
             z3.Or(self._sabs(int_min) != int_min, (-int_min) != int_min)),
        ]
        for label, cond in abs_checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Counterexample: FP32 (x < 0.0f) ? -x : x preserves -0.0f while FAbs(-0.0f) produces +0.0f!
        neg0 = z3.BitVecVal(0x80000000, 32)
        pos0 = z3.BitVecVal(0x00000000, 32)
        fneg0 = z3.fpBVToFP(neg0, z3.Float32())
        fpos0 = z3.fpBVToFP(pos0, z3.Float32())
        s_ce_fp = z3.Solver()
        # For x = -0.0f: (-0.0f < +0.0f) is false -> returns -0.0f (0x80000000), whereas fabs(-0.0f) == +0.0f (0x00000000)
        s_ce_fp.add(z3.If(z3.fpLT(fneg0, fpos0), pos0, neg0) != pos0)
        self._assert_sat(s_ce_fp, 'FP32 (x < 0.0f) ? -x : x != FAbs(x) on x = -0.0f')

        # Rule 5b: Cross-condition Select merge (bit-exact for arbitrary 32-bit a, b — int or FP32 raw bits!)
        nb1 = z3.Or(c1 == z0, c1 == m1)
        nb2 = z3.Or(c2 == z0, c2 == m1)
        lor = self._from_bool(z3.Or(self._bool_of(c1), self._bool_of(c2)))
        land = self._from_bool(z3.And(self._bool_of(c1), self._bool_of(c2)))

        s_or = z3.Solver()
        s_or.add(nb1, nb2, self._sel(c1, a, self._sel(c2, a, b)) != self._sel(lor, a, b))
        self._assert_unsat(s_or, 'Select(c1, a, Select(c2, a, b)) == Select(c1 || c2, a, b)')

        s_and = z3.Solver()
        s_and.add(nb1, nb2, self._sel(c1, self._sel(c2, a, b), b) != self._sel(land, a, b))
        self._assert_unsat(s_and, 'Select(c1, Select(c2, a, b), b) == Select(c1 && c2, a, b)')


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class ComparisonSelectTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_spirv_val()
        with tempfile.TemporaryDirectory(prefix='w32_sel_') as d:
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

    # --- 1. Rule 1: ISETP.LT + SEL -> SMin / UMin / SMax / UMax ---

    def test_sm53_minmax_idioms(self):
        cases = [
            ('SMin', True, 1, 2, GLSL_SMIN),
            ('SMax', True, 2, 1, GLSL_SMAX),
            ('UMin', False, 1, 2, GLSL_UMIN),
            ('UMax', False, 2, 1, GLSL_UMAX),
        ]
        for name, signed, arm1, arm2, glsl_op in cases:
            with self.subTest(name=name):
                info, msl = self.translate_sm53(
                    m_isetp_r(1, 2, LT, signed=signed, p_dst=0),
                    m_sel_r(3, arm1, arm2, p_src=0),
                )
                self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
                self.assertEqual(info['glsl_counts'].get(glsl_op, 0), 1, msl)

    def test_sm86_minmax_idioms(self):
        cases = [
            ('SMin', True, 1, 2, GLSL_SMIN),
            ('SMax', True, 2, 1, GLSL_SMAX),
            ('UMin', False, 1, 2, GLSL_UMIN),
            ('UMax', False, 2, 1, GLSL_UMAX),
        ]
        for name, signed, arm1, arm2, glsl_op in cases:
            with self.subTest(name=name):
                info, msl = self.translate_sm86(
                    a_isetp_r(1, 2, LT, signed=signed, p_dst=0),
                    a_sel_r(3, arm1, arm2, p_src=0),
                )
                self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
                self.assertEqual(info['glsl_counts'].get(glsl_op, 0), 1, msl)

    # --- 2. Rule 1b: Nested ISETP + SEL clamp [10, 100] -> SClamp / UClamp ---

    def test_sm53_clamp_idioms(self):
        for name, signed, glsl_op in [('SClamp', True, GLSL_SCLAMP), ('UClamp', False, GLSL_UCLAMP)]:
            with self.subTest(name=name):
                info, msl = self.translate_sm53(
                    m_isetp_i(1, 10, GT, signed=signed, p_dst=0),
                    m_sel_i(4, 1, 10, p_src=0),
                    m_isetp_i(4, 100, LT, signed=signed, p_dst=1),
                    m_sel_i(3, 4, 100, p_src=1),
                )
                self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
                self.assertEqual(info['glsl_counts'].get(glsl_op, 0), 1, msl)

    def test_sm86_clamp_idioms(self):
        for name, signed, glsl_op in [('SClamp', True, GLSL_SCLAMP), ('UClamp', False, GLSL_UCLAMP)]:
            with self.subTest(name=name):
                info, msl = self.translate_sm86(
                    a_isetp_i(1, 10, GT, signed=signed, p_dst=0),
                    a_sel_i(4, 1, 10, p_src=0),
                    a_isetp_i(4, 100, LT, signed=signed, p_dst=1),
                    a_sel_i(3, 4, 100, p_src=1),
                )
                self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
                self.assertEqual(info['glsl_counts'].get(glsl_op, 0), 1, msl)

    # --- 3. Rule 5a: Integer ISETP.LT x, 0 + INEG + SEL -> SAbs ---

    def test_sm53_integer_abs_idiom(self):
        info, msl = self.translate_sm53(
            m_iadd_r(4, RZ, 1, avg_mode=1),
            m_isetp_r(1, RZ, LT, signed=True, p_dst=0),
            m_sel_r(3, 4, 1, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SABS, 0), 1, msl)

    def test_sm86_integer_abs_idiom(self):
        info, msl = self.translate_sm86(
            a_iadd3_r(4, 1, RZ, RZ, neg_a=True),
            a_isetp_r(1, RZ, LT, signed=True, p_dst=0),
            a_sel_r(3, 4, 1, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SABS, 0), 1, msl)

    # --- 4. Rule 2: Integer ISETP.EQ x, y + SEL(x, y) -> copy elimination ---

    def test_sm53_equality_pinned_select_collapse(self):
        info, msl = self.translate_sm53(
            m_isetp_r(1, 2, EQ, signed=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_IEQUAL, 0), 0, msl)

    def test_sm86_equality_pinned_select_collapse(self):
        info, msl = self.translate_sm86(
            a_isetp_r(1, 2, EQ, signed=True, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_IEQUAL, 0), 0, msl)

    # --- 5. Rule 3: Single-use negated integer comparison -> inverted comparison ---

    def test_sm53_inverted_integer_comparison(self):
        # P0 = !(R1 <s R2) via secondary dest of ISETP; P1 = (R4 == R5) & P0; SEL R3, R6, R7, P1
        info, msl = self.translate_sm53(
            m_iadd_r(4, 1, 2),
            m_lop_r(5, 1, 2, 2),
            m_s2r(6, SR_TID_Z),
            m_iadd_r(7, 6, 1),
            m_isetp_r(1, 2, LT, signed=True, p_dst=PT, p_dst2=0),
            m_isetp_r(4, 5, EQ, signed=True, p_dst=1, p_in=0, bop=0),
            m_sel_r(3, 6, 7, p_src=1),
        )
        self.assertEqual(info['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SLESS_THAN, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SGREATER_THAN_EQUAL, 0), 1, msl)

    def test_sm86_inverted_integer_comparison(self):
        info, msl = self.translate_sm86(
            a_iadd3_r(4, 1, 2),
            a_lop3_r(5, 1, 2, RZ, 0x3c),
            a_s2r(6, SR_TID_Z),
            a_iadd3_r(7, 6, 1),
            a_isetp_r(1, 2, LT, signed=True, p_dst=PT, p_dst2=0),
            a_isetp_r(4, 5, EQ, signed=True, p_dst=1, p_in=0, bop=0),
            a_sel_r(3, 6, 7, p_src=1),
        )
        self.assertEqual(info['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SLESS_THAN, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SGREATER_THAN_EQUAL, 0), 1, msl)

    # --- 6. Rule 4: Unsigned boundary ISETP.GE.U32 x, 0 tautology -> folded constant ---

    def test_sm53_unsigned_boundary_tautology(self):
        info, msl = self.translate_sm53(
            m_isetp_r(1, RZ, GE, signed=False, p_dst=0),
            m_sel_i(3, 1, 99, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_UGREATER_THAN_EQUAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)

    def test_sm86_unsigned_boundary_tautology(self):
        info, msl = self.translate_sm86(
            a_isetp_r(1, RZ, GE, signed=False, p_dst=0),
            a_sel_i(3, 1, 99, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_UGREATER_THAN_EQUAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)

    # --- 7. Rule 5b: Cross-condition Select merge (LogicalOr & LogicalAnd) ---

    def test_sm53_cross_condition_select_merge(self):
        # Select(c1, a, Select(c2, a, b)) -> Select(c1 || c2, a, b)
        info_or, msl_or = self.translate_sm53(
            m_iadd_r(6, 1, 2),
            m_lop_r(7, 1, 2, 2),
            m_isetp_i(1, 5, LT, signed=True, p_dst=0),
            m_isetp_i(2, 7, LT, signed=True, p_dst=1),
            m_sel_r(4, 6, 7, p_src=1),
            m_sel_r(3, 6, 4, p_src=0),
        )
        self.assertEqual(info_or['fn_counts'].get(OP_SELECT, 0), 1, msl_or)
        self.assertEqual(info_or['fn_counts'].get(OP_LOGICAL_OR, 0), 1, msl_or)

        # Select(c1, Select(c2, a, b), b) -> Select(c1 && c2, a, b)
        info_and, msl_and = self.translate_sm53(
            m_iadd_r(6, 1, 2),
            m_lop_r(7, 1, 2, 2),
            m_isetp_i(1, 5, LT, signed=True, p_dst=0),
            m_isetp_i(2, 7, LT, signed=True, p_dst=1),
            m_sel_r(4, 6, 7, p_src=1),
            m_sel_r(3, 4, 7, p_src=0),
        )
        self.assertEqual(info_and['fn_counts'].get(OP_SELECT, 0), 1, msl_and)
        self.assertEqual(info_and['fn_counts'].get(OP_LOGICAL_AND, 0), 1, msl_and)

    def test_sm86_cross_condition_select_merge(self):
        # Select(c1, a, Select(c2, a, b)) -> Select(c1 || c2, a, b)
        info_or, msl_or = self.translate_sm86(
            a_iadd3_r(6, 1, 2),
            a_lop3_r(7, 1, 2, RZ, 0x3c),
            a_isetp_i(1, 5, LT, signed=True, p_dst=0),
            a_isetp_i(2, 7, LT, signed=True, p_dst=1),
            a_sel_r(4, 6, 7, p_src=1),
            a_sel_r(3, 6, 4, p_src=0),
        )
        self.assertEqual(info_or['fn_counts'].get(OP_SELECT, 0), 1, msl_or)
        self.assertEqual(info_or['fn_counts'].get(OP_LOGICAL_OR, 0), 1, msl_or)

        # Select(c1, Select(c2, a, b), b) -> Select(c1 && c2, a, b)
        info_and, msl_and = self.translate_sm86(
            a_iadd3_r(6, 1, 2),
            a_lop3_r(7, 1, 2, RZ, 0x3c),
            a_isetp_i(1, 5, LT, signed=True, p_dst=0),
            a_isetp_i(2, 7, LT, signed=True, p_dst=1),
            a_sel_r(4, 6, 7, p_src=1),
            a_sel_r(3, 4, 7, p_src=0),
        )
        self.assertEqual(info_and['fn_counts'].get(OP_SELECT, 0), 1, msl_and)
        self.assertEqual(info_and['fn_counts'].get(OP_LOGICAL_AND, 0), 1, msl_and)

    # --- 8. bit0_mask preservation (sm53 + sm86) ---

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
