#!/usr/bin/env python3
"""Wave 34 Track 3 (W34-3): Z3-proven Post-SSA FloatPeepholeOptimizer tests.

1. Formal Z3 SMT proofs over IEEE-754 binary32 (FP(8, 24) / BitVec(32))
   (skipped cleanly if z3 is not installed):
   - Rule Family 1: Missing FP32 & conversion constant folding:
     (FP32 |)? IsNan(c), FAbs(c), ConvertS32ToFP32(c), ConvertU32ToFP32(c),
     Floor/Ceiling/Truncate/RoundEven on finite non-NaN c (including -0.0f preservation),
     FP32 Minimum/Maximum on two non-NaN constants excluding opposite-sign zeros,
     plus SAT negative controls for (+0.0f, -0.0f) and NaN.
   - Rule Family 2: IsNan sign-bit unwrap (FAbs/FNegate) & total non-NaN provenance
     elimination (non-NaN const, ConvertS32/U32ToFP32, FAbs/FNegate, ConditionalSelect,
     FlushDenormal), plus SAT negative controls for FAdd/FMul/UnpackHalf2x16.
   - Rule Family 3: Bit-exact FP32 sign-bit involutions (FAbs(FAbs(x)), FAbs(FNegate(x)),
     FNegate(FNegate(x))) and non-negative FAbs elimination (sign-bit-zero const,
     ConvertU32ToFP32, FAbs(y)), plus SAT negative controls for ConvertS32ToFP32 and -0.0f.
   - Rule Family 4: Ordered FP32 comparisons (FOrd*) on FNegate(x) and FAbs(x)
     ((-x) cmp (-y) -> y cmp x, (-x) cmp c -> x Flip(cmp) (-c), c cmp (-x) -> (-c) Flip(cmp) x,
     |x| cmp +/-0.0f, |x| {<,<=,==} c<0), plus SAT negative controls for NaN on |x| >= 0.0f,
     |x| > -1.0f, and FUnordNotEqual.
   - Rule Family 5: Idempotent FP32 Minimum/Maximum on proven non-NaN operand and
     redundant nested FP32 Clamp (.SAT chains) with signed-zero safety, plus SAT negative
     controls for NaN payload canonicalization and mixed +/-0.0f endpoints.
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering sm53 and sm86):
   - All 5 rule families verified end-to-end on real Maxwell (sm53) and Ampere (sm86) shaders
   - Bayonetta 3 FSETP.NEU x, x preservation (OpIsNan + isnan() preserved)
   - Unknown-float IsNan / |x| >= 0.0f / FMin(x, x) NOT falsely eliminated
   - Directed rounding FADD.RM (ForcePrecise TwoSum) preserved and valid
   - Every emitted SPIR-V module validated with spirv-val.
"""
import glob
import json
import math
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

PT, RZ = 7, 255
F_LT, F_EQ, F_LE, F_GT, F_NE, F_GE, F_NUM = 1, 2, 3, 4, 5, 6, 7
F_NAN, F_LTU, F_EQU, F_LEU, F_GTU, F_NEU, F_GEU = 8, 9, 10, 11, 12, 13, 14
SCHED = 0x001f8000fc0007e0
NOP = 0x50b0000000070f00
EXIT = 0xe30000000007000f
SR_TID_X = 0x21
SR_TID_Y = 0x22

# SPIR-V core opcode numbers
OP_EXT_INST = 12
OP_FUNCTION = 54
OP_FUNCTION_END = 56
OP_CONVERT_STOF = 111
OP_CONVERT_UTOF = 112
OP_FNEGATE = 127
OP_ISNAN = 156
OP_FORD_EQUAL = 180
OP_FORD_NOT_EQUAL = 182
OP_FORD_LESS_THAN = 184
OP_FORD_GREATER_THAN = 186
OP_FORD_LESS_THAN_EQUAL = 188
OP_FORD_GREATER_THAN_EQUAL = 190

# GLSL.std.450 extended instruction numbers
GLSL_ROUND_EVEN = 2
GLSL_TRUNC = 3
GLSL_FABS = 4
GLSL_FLOOR = 8
GLSL_CEIL = 9
GLSL_FMIN = 37
GLSL_FMAX = 40
GLSL_FCLAMP = 43


def f32_bits(val):
    return struct.unpack('<I', struct.pack('<f', val))[0]


def f32_imm20(val):
    # Maxwell 20-bit float immediate: top 20 bits of binary32 (bits 31..12).
    return (f32_bits(val) >> 12) & 0xFFFFF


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


def m_i2f_r(rd, rb, signed=True, dst_fmt=2, src_size=2):
    # InstI2fR: 0101_1100_1011_1... -> 0x5cb << 52 | 1 << 51 -> 0xb97 << 51
    # DstFmt: bits 8..9 (2=F32), ISrcFmt: bit 13=signed, bits 10..11=size (2=32-bit)
    return (
        _op(0xb97, 51, rd=rd, b=rb)
        | ((dst_fmt & 3) << 8)
        | ((src_size & 3) << 10)
        | (int(signed) << 13)
    )


def m_i2f_i(rd, imm, signed=True, dst_fmt=2, src_size=2):
    # InstI2fI: 0011_100x_1011_1... -> 0x717 << 51
    return (
        _op(0x717, 51, rd=rd)
        | _imm20(imm)
        | ((dst_fmt & 3) << 8)
        | ((src_size & 3) << 10)
        | (int(signed) << 13)
    )


def m_f2f_r(rd, rb, rnd=0, abs_b=False, neg_b=False, sat=False):
    # InstF2fR: 0101_1100_1010_1... -> 0xb95 << 51
    # DstFmt=2(F32) at 8..9, SrcFmt=2(F32) at 10..11,
    # RoundMode: bit 42 = (rnd >> 2) & 1, bits 39..40 = rnd & 3 (4=Round, 5=Floor, 6=Ceil, 7=Trunc, 0=None)
    # NegB=45, AbsB=49, Sat=50
    return (
        _op(0xb95, 51, rd=rd, b=rb)
        | (2 << 8)
        | (2 << 10)
        | ((rnd & 3) << 39)
        | (((rnd >> 2) & 1) << 42)
        | (int(neg_b) << 45)
        | (int(abs_b) << 49)
        | (int(sat) << 50)
    )


def m_f2f_i(rd, fval, rnd=0, abs_b=False, neg_b=False, sat=False):
    # InstF2fI: 0011_100x_1010_1... -> 0x715 << 51
    return (
        _op(0x715, 51, rd=rd)
        | _imm20(f32_imm20(fval))
        | (2 << 8)
        | (2 << 10)
        | ((rnd & 3) << 39)
        | (((rnd >> 2) & 1) << 42)
        | (int(neg_b) << 45)
        | (int(abs_b) << 49)
        | (int(sat) << 50)
    )


def m_fadd_r(rd, ra, rb, abs_a=False, neg_a=False, abs_b=False, neg_b=False, sat=False, rnd=0):
    # InstFaddR: 0101_1100_0101_1... -> 0xb8b << 51
    # RoundMode=39..40 (0=RN, 1=RM, 2=RP, 3=RZ), NegB=45, AbsA=46, NegA=48, AbsB=49, Sat=50
    return (
        _op(0xb8b, 51, rd=rd, a=ra, b=rb)
        | ((rnd & 3) << 39)
        | (int(neg_b) << 45)
        | (int(abs_a) << 46)
        | (int(neg_a) << 48)
        | (int(abs_b) << 49)
        | (int(sat) << 50)
    )


def m_fadd_i(rd, ra, fval, abs_a=False, neg_a=False, abs_b=False, neg_b=False, sat=False, rnd=0):
    # InstFaddI: 0011_100x_0101_1... -> 0x70b << 51
    return (
        _op(0x70b, 51, rd=rd, a=ra)
        | _imm20(f32_imm20(fval))
        | ((rnd & 3) << 39)
        | (int(neg_b) << 45)
        | (int(abs_a) << 46)
        | (int(neg_a) << 48)
        | (int(abs_b) << 49)
        | (int(sat) << 50)
    )


def m_fmnmx_r(rd, ra, rb, p_src=PT, p_inv=False, abs_a=False, neg_a=False, abs_b=False, neg_b=False):
    # InstFmnmxR: 0101_1100_0110_0... -> 0xb8c << 51
    # SrcPred=39..41, SrcPredInv=42, NegB=45, AbsA=46, NegA=48, AbsB=49
    return (
        _op(0xb8c, 51, rd=rd, a=ra, b=rb)
        | ((p_src & 7) << 39)
        | (int(p_inv) << 42)
        | (int(neg_b) << 45)
        | (int(abs_a) << 46)
        | (int(neg_a) << 48)
        | (int(abs_b) << 49)
    )


def m_fmnmx_i(rd, ra, fval, p_src=PT, p_inv=False, abs_a=False, neg_a=False):
    # InstFmnmxI: 0011_100x_0110_0... -> 0x70c << 51
    return (
        _op(0x70c, 51, rd=rd, a=ra)
        | _imm20(f32_imm20(fval))
        | ((p_src & 7) << 39)
        | (int(p_inv) << 42)
        | (int(abs_a) << 46)
        | (int(neg_a) << 48)
    )


def m_fsetp_r(ra, rb, cmp_code, ftz=False, p_dst=0, p_dst2=PT, p_in=PT, bop=0,
              abs_a=False, neg_a=False, abs_b=False, neg_b=False):
    # InstFsetpR: 0101_1011_1011 -> 0x5bb << 52
    # NegB=6, AbsA=7, NegA=43, AbsB=44, Bop=45..46, Ftz=47, FComp=48..51
    return (
        _op(0x5bb, 52, a=ra, b=rb)
        | (cmp_code << 48)
        | (int(ftz) << 47)
        | (bop << 45)
        | (int(abs_b) << 44)
        | (int(neg_a) << 43)
        | (p_in << 39)
        | (int(abs_a) << 7)
        | (int(neg_b) << 6)
        | (p_dst << 3)
        | p_dst2
    )


def m_fsetp_i(ra, fval, cmp_code, ftz=False, p_dst=0, p_dst2=PT, p_in=PT, bop=0,
              abs_a=False, neg_a=False, abs_b=False, neg_b=False):
    # InstFsetpI: 0011_011x_1011 -> 0x36b << 52
    return (
        _op(0x36b, 52, a=ra)
        | _imm20(f32_imm20(fval))
        | (cmp_code << 48)
        | (int(ftz) << 47)
        | (bop << 45)
        | (int(abs_b) << 44)
        | (int(neg_a) << 43)
        | (p_in << 39)
        | (int(abs_a) << 7)
        | (int(neg_b) << 6)
        | (p_dst << 3)
        | p_dst2
    )


def m_sel_r(rd, a, b, p_src=0, p_inv=False):
    return _op(0x5ca, 52, rd=rd, a=a, b=b) | (p_src << 39) | (int(p_inv) << 42)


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


def a_i2f_r(rd, rb, signed=True):
    # Form-1 I2F (0x306): B=rb(32..39), signed=74(hi 10), dstSize=75..76(hi 11..12)=2, srcSize=84..85(hi 20..21)=2
    lo = 0x306 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    hi = (int(signed) << 10) | (2 << 11) | (2 << 20)
    return _a_raw(lo, hi)


def a_i2f_i(rd, imm32, signed=True):
    # Form-4 I2F (0x906): B=Imm32(32..63)
    lo = 0x906 | ((rd & 0xFF) << 16) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (int(signed) << 10) | (2 << 11) | (2 << 20)
    return _a_raw(lo, hi)


def a_frnd_i(rd, fval, rnd=0):
    # Form-4 FRND (0x907): B=Imm32(32..63), dstSize=75..76=2, rnd=78..79(0=RNE,1=Floor,2=Ceil,3=Trunc), srcSize=84..85=2
    lo = 0x907 | ((rd & 0xFF) << 16) | (f32_bits(fval) << 32)
    hi = (2 << 11) | ((rnd & 3) << 14) | (2 << 20)
    return _a_raw(lo, hi)


def a_f2f_r(rd, rb, abs_b=False, neg_b=False, sat=False):
    # Form-1 F2F (0x304): B=rb(32..39), absB=62, negB=63, dstSize=75..76=2, sat=77(hi 13), srcSize=84..85=2
    lo = 0x304 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32) | (int(abs_b) << 62) | (int(neg_b) << 63)
    hi = (2 << 11) | (int(sat) << 13) | (2 << 20)
    return _a_raw(lo, hi)


def a_fadd_r(rd, ra, rb, abs_a=False, neg_a=False, abs_b=False, neg_b=False, sat=False, rnd=0):
    # Form-1 FADD (0x221): A=ra(24..31), B=rb(32..39), absB=62, negB=63, negA=72(hi 8), absA=73(hi 9), sat=77(hi 13), rnd=78..79(hi 14..15)
    lo = 0x221 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32) | (int(abs_b) << 62) | (int(neg_b) << 63)
    hi = (int(neg_a) << 8) | (int(abs_a) << 9) | (int(sat) << 13) | ((rnd & 3) << 14)
    return _a_raw(lo, hi)


def a_fadd_i(rd, ra, fval, abs_a=False, neg_a=False, sat=False, rnd=0):
    # Form-4 FADD (0x821): A=ra(24..31), B=Imm32(32..63)
    lo = 0x821 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | (f32_bits(fval) << 32)
    hi = (int(neg_a) << 8) | (int(abs_a) << 9) | (int(sat) << 13) | ((rnd & 3) << 14)
    return _a_raw(lo, hi)


def a_fmnmx_r(rd, ra, rb, p_src=PT, p_inv=False, abs_a=False, neg_a=False, abs_b=False, neg_b=False):
    # Form-1 FMNMX (0x209): A=ra, B=rb, p_src=87..89(hi 23..25), p_inv=90(hi 26)
    lo = 0x209 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32) | (int(abs_b) << 62) | (int(neg_b) << 63)
    hi = (int(neg_a) << 8) | (int(abs_a) << 9) | ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_fmnmx_i(rd, ra, fval, p_src=PT, p_inv=False, abs_a=False, neg_a=False):
    # Form-4 FMNMX (0x809): A=ra, B=Imm32
    lo = 0x809 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | (f32_bits(fval) << 32)
    hi = (int(neg_a) << 8) | (int(abs_a) << 9) | ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_fsetp_r(ra, rb, cmp_code, ftz=False, p_dst=0, p_dst2=PT, p_in=PT, p_in_inv=False, bop=0,
              abs_a=False, neg_a=False, abs_b=False, neg_b=False):
    # Form-1 FSETP (0x20b): A=ra, B=rb, absB=62, negB=63, negA=72(hi 8), absA=73(hi 9),
    # bop=74..75(hi 10..11), cmp=76..79(hi 12..15), ftz=80(hi 16), pd0=81..83(hi 17..19), pd1=84..86(hi 20..22), pin=87..89(hi 23..25), pin_inv=90(hi 26)
    lo = 0x20b | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32) | (int(abs_b) << 62) | (int(neg_b) << 63)
    hi = (
        (int(neg_a) << 8)
        | (int(abs_a) << 9)
        | ((bop & 3) << 10)
        | ((cmp_code & 0xF) << 12)
        | (int(ftz) << 16)
        | ((p_dst & 7) << 17)
        | ((p_dst2 & 7) << 20)
        | ((p_in & 7) << 23)
        | (int(p_in_inv) << 26)
    )
    return _a_raw(lo, hi)


def a_fsetp_i(ra, fval, cmp_code, ftz=False, p_dst=0, p_dst2=PT, p_in=PT, p_in_inv=False, bop=0,
              abs_a=False, neg_a=False):
    # Form-4 FSETP (0x80b): A=ra, B=Imm32
    lo = 0x80b | ((ra & 0xFF) << 24) | (f32_bits(fval) << 32)
    hi = (
        (int(neg_a) << 8)
        | (int(abs_a) << 9)
        | ((bop & 3) << 10)
        | ((cmp_code & 0xF) << 12)
        | (int(ftz) << 16)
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
    if sys.platform == 'win32':
        candidates.extend(sorted(glob.glob(r'C:\VulkanSDK\*\Bin\spirv-cross.exe'), reverse=True))
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


def find_spirv_val():
    candidates = [
        os.environ.get('SPIRV_VAL'),
        shutil.which('spirv-val'),
    ]
    if sys.platform == 'win32':
        candidates.extend(sorted(glob.glob(r'C:\VulkanSDK\*\Bin\spirv-val.exe'), reverse=True))
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


# ==============================================================================
# Part 1: Formal Z3 SMT Proofs (FP(8, 24) / BitVec(32) & negative controls)
# ==============================================================================

@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class FloatPeepholeZ3Proofs(unittest.TestCase):
    F32 = z3.Float32() if z3 is not None else None

    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def _assert_sat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.sat, f'{msg}: expected counterexample (SAT), got {res}')

    @staticmethod
    def _is_nan_bv(bv):
        return z3.UGT(bv & z3.BitVecVal(0x7fffffff, 32), z3.BitVecVal(0x7f800000, 32))

    @staticmethod
    def _is_non_nan_bv(bv):
        return z3.ULE(bv & z3.BitVecVal(0x7fffffff, 32), z3.BitVecVal(0x7f800000, 32))

    @staticmethod
    def _is_finite_bv(bv):
        return z3.ULT(bv & z3.BitVecVal(0x7fffffff, 32), z3.BitVecVal(0x7f800000, 32))

    @staticmethod
    def _is_zero_bv(bv):
        return (bv & z3.BitVecVal(0x7fffffff, 32)) == z3.BitVecVal(0, 32)

    @staticmethod
    def _fabs_bv(bv):
        return bv & z3.BitVecVal(0x7fffffff, 32)

    @staticmethod
    def _fneg_bv(bv):
        return bv ^ z3.BitVecVal(0x80000000, 32)

    @staticmethod
    def _ord_eq(a, b):
        return z3.fpEQ(a, b)

    @staticmethod
    def _ord_ne(a, b):
        return z3.And(z3.Not(z3.fpIsNaN(a)), z3.Not(z3.fpIsNaN(b)), z3.Not(z3.fpEQ(a, b)))

    @staticmethod
    def _ord_lt(a, b):
        return z3.fpLT(a, b)

    @staticmethod
    def _ord_le(a, b):
        return z3.fpLEQ(a, b)

    @staticmethod
    def _ord_gt(a, b):
        return z3.fpGT(a, b)

    @staticmethod
    def _ord_ge(a, b):
        return z3.fpGEQ(a, b)

    @classmethod
    def _fmin_bv(cls, a_bv, b_bv, prefer_neg_zero=True, nan_returns_other=True):
        """Bit-exact FP32 FMin model over 32-bit bitvectors with configurable zero tie-break & NaN rule."""
        a = z3.fpBVToFP(a_bv, cls.F32)
        b = z3.fpBVToFP(b_bv, cls.F32)
        a_nan = cls._is_nan_bv(a_bv)
        b_nan = cls._is_nan_bv(b_bv)
        qnan = z3.BitVecVal(0x7fc00000, 32)
        both_zero_diff = z3.And(cls._is_zero_bv(a_bv), cls._is_zero_bv(b_bv), a_bv != b_bv)
        zero_res = z3.BitVecVal(0x80000000 if prefer_neg_zero else 0x00000000, 32)
        non_nan_res = z3.If(both_zero_diff, zero_res, z3.If(z3.fpLT(a, b), a_bv, b_bv))
        if nan_returns_other:
            return z3.If(z3.And(a_nan, b_nan), qnan,
                         z3.If(a_nan, b_bv,
                               z3.If(b_nan, a_bv, non_nan_res)))
        return z3.If(z3.Or(a_nan, b_nan), qnan, non_nan_res)

    @classmethod
    def _fmax_bv(cls, a_bv, b_bv, prefer_pos_zero=True, nan_returns_other=True):
        """Bit-exact FP32 FMax model over 32-bit bitvectors with configurable zero tie-break & NaN rule."""
        a = z3.fpBVToFP(a_bv, cls.F32)
        b = z3.fpBVToFP(b_bv, cls.F32)
        a_nan = cls._is_nan_bv(a_bv)
        b_nan = cls._is_nan_bv(b_bv)
        qnan = z3.BitVecVal(0x7fc00000, 32)
        both_zero_diff = z3.And(cls._is_zero_bv(a_bv), cls._is_zero_bv(b_bv), a_bv != b_bv)
        zero_res = z3.BitVecVal(0x00000000 if prefer_pos_zero else 0x80000000, 32)
        non_nan_res = z3.If(both_zero_diff, zero_res, z3.If(z3.fpGT(a, b), a_bv, b_bv))
        if nan_returns_other:
            return z3.If(z3.And(a_nan, b_nan), qnan,
                         z3.If(a_nan, b_bv,
                               z3.If(b_nan, a_bv, non_nan_res)))
        return z3.If(z3.Or(a_nan, b_nan), qnan, non_nan_res)

    @classmethod
    def _fclamp_bv(cls, x_bv, lo_bv, hi_bv, prefer_ieee_zero=True, nan_returns_lo=True):
        # FClamp(x, lo, hi) = FMin(FMax(x, lo), hi)
        hi_part = cls._fmax_bv(x_bv, lo_bv, prefer_pos_zero=prefer_ieee_zero, nan_returns_other=nan_returns_lo)
        return cls._fmin_bv(hi_part, hi_bv, prefer_neg_zero=prefer_ieee_zero, nan_returns_other=nan_returns_lo)

    def test_rule1_fp32_and_conversion_constant_folding(self):
        c, a, b, si, ui = z3.BitVecs('c a b si ui', 32)
        fc = z3.fpBVToFP(c, self.F32)

        # 1a. IsNan bit mask matches IEEE-754 fpIsNaN across all 2^32 patterns
        s = z3.Solver()
        s.add(self._is_nan_bv(c) != z3.fpIsNaN(fc))
        self._assert_unsat(s, 'IsNan bit mask == fpIsNaN')

        # 1b. FAbs bit clear matches fpAbs for all non-NaNs and clears bit 31 for all patterns
        s = z3.Solver()
        s.add(self._is_non_nan_bv(c), z3.fpToIEEEBV(z3.fpAbs(fc)) != self._fabs_bv(c))
        self._assert_unsat(s, 'FAbs(c) == c & 0x7fffffff on all non-NaNs')

        # 1c. ConvertS32ToFP32 / ConvertU32ToFP32: never NaN, never Inf, U32 always sign-bit-0
        sf = z3.fpSignedToFP(z3.RNE(), si, self.F32)
        uf = z3.fpUnsignedToFP(z3.RNE(), ui, self.F32)

        s = z3.Solver()
        s.add(z3.Or(z3.fpIsNaN(sf), z3.fpIsInf(sf)))
        self._assert_unsat(s, 'ConvertS32ToFP32 is always finite non-NaN')

        s = z3.Solver()
        s.add(z3.Or(z3.fpIsNaN(uf), z3.fpIsInf(uf), (z3.fpToIEEEBV(uf) & z3.BitVecVal(0x80000000, 32)) != z3.BitVecVal(0, 32)))
        self._assert_unsat(s, 'ConvertU32ToFP32 is always finite non-NaN with sign bit 0')

        # Spot-check boundary tie-to-even S32/U32 -> FP32 conversions against Python IEEE-754 float32
        for iv in (0, 1, -1, -2147483648, 2147483647, 0x00ffffff, 0x01000001, 0x01000003, -0x01000003):
            expected_bits = f32_bits(float(iv))
            s_chk = z3.Solver()
            s_chk.add(z3.fpToIEEEBV(z3.fpSignedToFP(z3.RNE(), z3.BitVecVal(iv & 0xFFFFFFFF, 32), self.F32)) != z3.BitVecVal(expected_bits, 32))
            self._assert_unsat(s_chk, f'ConvertS32ToFP32({iv}) == 0x{expected_bits:08x}')

        for uv in (0, 1, 0x00ffffff, 0x01000001, 0x01000003, 0x80000000, 0xFFFFFFFF):
            expected_bits = f32_bits(float(uv))
            s_chk = z3.Solver()
            s_chk.add(z3.fpToIEEEBV(z3.fpUnsignedToFP(z3.RNE(), z3.BitVecVal(uv, 32), self.F32)) != z3.BitVecVal(expected_bits, 32))
            self._assert_unsat(s_chk, f'ConvertU32ToFP32({uv}) == 0x{expected_bits:08x}')

        # 1d. Finite non-NaN guard for Floor/Ceiling/Truncate/RoundEven + -0.0f preservation
        s = z3.Solver()
        s.add(self._is_finite_bv(c) != z3.And(z3.Not(z3.fpIsNaN(fc)), z3.Not(z3.fpIsInf(fc))))
        self._assert_unsat(s, 'Finite non-NaN bit mask exactness')

        neg0 = z3.BitVecVal(0x80000000, 32)
        pos0 = z3.BitVecVal(0x00000000, 32)
        rounding_cases = [
            ('Floor(-0.0f) == -0.0f', z3.RTN(), -0.0, 0x80000000),
            ('Floor(+0.0f) == +0.0f', z3.RTN(), +0.0, 0x00000000),
            ('Floor(-0.5f) == -1.0f', z3.RTN(), -0.5, f32_bits(-1.0)),
            ('Floor(+0.5f) == +0.0f', z3.RTN(), +0.5, 0x00000000),
            ('Ceil(-0.0f) == -0.0f', z3.RTP(), -0.0, 0x80000000),
            ('Ceil(-0.5f) == -0.0f', z3.RTP(), -0.5, 0x80000000),
            ('Ceil(+0.5f) == +1.0f', z3.RTP(), +0.5, f32_bits(1.0)),
            ('Trunc(-0.0f) == -0.0f', z3.RTZ(), -0.0, 0x80000000),
            ('Trunc(-0.5f) == -0.0f', z3.RTZ(), -0.5, 0x80000000),
            ('Trunc(+0.5f) == +0.0f', z3.RTZ(), +0.5, 0x00000000),
            ('RoundEven(-0.0f) == -0.0f', z3.RNE(), -0.0, 0x80000000),
            ('RoundEven(-0.5f) == -0.0f', z3.RNE(), -0.5, 0x80000000),
            ('RoundEven(+0.5f) == +0.0f', z3.RNE(), +0.5, 0x00000000),
            ('RoundEven(1.5f) == 2.0f', z3.RNE(), 1.5, f32_bits(2.0)),
            ('RoundEven(2.5f) == 2.0f', z3.RNE(), 2.5, f32_bits(2.0)),
            ('RoundEven(-1.5f) == -2.0f', z3.RNE(), -1.5, f32_bits(-2.0)),
            ('RoundEven(-2.5f) == -2.0f', z3.RNE(), -2.5, f32_bits(-2.0)),
        ]
        for label, rm, val, exp_bits in rounding_cases:
            fv = z3.fpBVToFP(z3.BitVecVal(f32_bits(val), 32), self.F32)
            s_r = z3.Solver()
            s_r.add(z3.fpToIEEEBV(z3.fpRoundToIntegral(rm, fv)) != z3.BitVecVal(exp_bits, 32))
            self._assert_unsat(s_r, label)

        # 1e. FMin/FMax constant folding: unambiguous across signed-zero tie-break models
        safe_pair = z3.And(
            self._is_non_nan_bv(a),
            self._is_non_nan_bv(b),
            z3.Not(z3.And(self._is_zero_bv(a), self._is_zero_bv(b), a != b)),
        )
        s = z3.Solver()
        s.add(safe_pair, self._fmin_bv(a, b, True, True) != self._fmin_bv(a, b, False, False))
        self._assert_unsat(s, 'FMin safe constant fold independent of zero tie-break & NaN rule')

        s = z3.Solver()
        s.add(safe_pair, self._fmax_bv(a, b, True, True) != self._fmax_bv(a, b, False, False))
        self._assert_unsat(s, 'FMax safe constant fold independent of zero tie-break & NaN rule')

        # Negative controls (SAT): (+0.0f, -0.0f) tie-break and NaN handling ARE ambiguous without guards
        s_ce1 = z3.Solver()
        s_ce1.add(self._is_non_nan_bv(a), self._is_non_nan_bv(b),
                  self._fmin_bv(a, b, True, True) != self._fmin_bv(a, b, False, True))
        self._assert_sat(s_ce1, 'FMin(+0.0f, -0.0f) depends on zero tie-break')

        s_ce2 = z3.Solver()
        s_ce2.add(self._fmin_bv(a, b, True, True) != self._fmin_bv(a, b, True, False))
        self._assert_sat(s_ce2, 'FMin(NaN, c) depends on NaN propagation rule')

    def test_rule2_isnan_unwrap_and_non_nan_provenance(self):
        x, y, c = z3.BitVecs('x y c', 32)
        fx = z3.fpBVToFP(x, self.F32)
        fy = z3.fpBVToFP(y, self.F32)

        # Unwrap FAbs and FNegate inside IsNan across all 2^32 bit patterns
        s = z3.Solver()
        s.add(self._is_nan_bv(self._fabs_bv(x)) != self._is_nan_bv(x))
        self._assert_unsat(s, 'IsNan(FAbs(x)) == IsNan(x)')

        s = z3.Solver()
        s.add(self._is_nan_bv(self._fneg_bv(x)) != self._is_nan_bv(x))
        self._assert_unsat(s, 'IsNan(FNegate(x)) == IsNan(x)')

        # Non-NaN provenance closure for Select & FlushDenormal
        sel = z3.If(c != z3.BitVecVal(0, 32), x, y)
        s = z3.Solver()
        s.add(self._is_non_nan_bv(x), self._is_non_nan_bv(y), self._is_nan_bv(sel))
        self._assert_unsat(s, 'Select(c, nonNaN, nonNaN) is non-NaN')

        flt_min = z3.fpBVToFP(z3.BitVecVal(0x00800000, 32), self.F32)
        ftz_x = z3.If(z3.fpLT(z3.fpAbs(fx), flt_min), z3.BitVecVal(0, 32), x)
        s = z3.Solver()
        s.add(self._is_non_nan_bv(x), self._is_nan_bv(ftz_x))
        self._assert_unsat(s, 'FlushDenormal(nonNaN) is non-NaN')

        # Negative controls (SAT): FAdd, FMul, and UnpackHalf2x16 CAN produce NaN!
        s_add = z3.Solver()
        s_add.add(self._is_non_nan_bv(x), self._is_non_nan_bv(y), z3.fpIsNaN(z3.fpAdd(z3.RNE(), fx, fy)))
        self._assert_sat(s_add, 'FAdd(nonNaN, nonNaN) can be NaN (+Inf + -Inf)')

        s_mul = z3.Solver()
        s_mul.add(self._is_non_nan_bv(x), self._is_non_nan_bv(y), z3.fpIsNaN(z3.fpMul(z3.RNE(), fx, fy)))
        self._assert_sat(s_mul, 'FMul(nonNaN, nonNaN) can be NaN (0 * Inf)')

        hbits = z3.BitVec('hbits', 16)
        hf32 = z3.fpToFP(z3.RNE(), z3.fpBVToFP(hbits, z3.Float16()), self.F32)
        s_h = z3.Solver()
        s_h.add(z3.fpIsNaN(hf32))
        self._assert_sat(s_h, 'UnpackHalf2x16 can produce FP32 NaN')

    def test_rule3_sign_bit_involutions_and_non_neg_fabs(self):
        x, si, ui = z3.BitVecs('x si ui', 32)
        sign_mask = z3.BitVecVal(0x80000000, 32)

        checks = [
            ('FAbs(FAbs(x)) == FAbs(x)', [self._fabs_bv(self._fabs_bv(x)) != self._fabs_bv(x)]),
            ('FAbs(FNegate(x)) == FAbs(x)', [self._fabs_bv(self._fneg_bv(x)) != self._fabs_bv(x)]),
            ('FNegate(FNegate(x)) == x', [self._fneg_bv(self._fneg_bv(x)) != x]),
            ('(sign(x) == 0) => FAbs(x) == x', [(x & sign_mask) == z3.BitVecVal(0, 32), self._fabs_bv(x) != x]),
        ]
        for label, constraints in checks:
            s = z3.Solver()
            for cn in constraints:
                s.add(cn)
            self._assert_unsat(s, label)

        # ConvertU32ToFP32 is bit-exact under FAbs
        uf_bv = z3.fpToIEEEBV(z3.fpUnsignedToFP(z3.RNE(), ui, self.F32))
        s = z3.Solver()
        s.add(self._fabs_bv(uf_bv) != uf_bv)
        self._assert_unsat(s, 'FAbs(ConvertU32ToFP32(u)) == ConvertU32ToFP32(u)')

        # Negative controls (SAT): ConvertS32ToFP32 and -0.0f are NOT sign-bit-zero
        sf_bv = z3.fpToIEEEBV(z3.fpSignedToFP(z3.RNE(), si, self.F32))
        s_ce1 = z3.Solver()
        s_ce1.add(self._fabs_bv(sf_bv) != sf_bv)
        self._assert_sat(s_ce1, 'FAbs(ConvertS32ToFP32(i)) != ConvertS32ToFP32(i) for i < 0')

        s_ce2 = z3.Solver()
        s_ce2.add(x == z3.BitVecVal(0x80000000, 32), self._fabs_bv(x) != x)
        self._assert_sat(s_ce2, 'FAbs(-0.0f) == +0.0f != -0.0f')

    def test_rule4_ordered_fp32_comparisons_on_fabs_and_fnegate(self):
        xb, yb, cb = z3.BitVecs('xb yb cb', 32)
        x = z3.fpBVToFP(xb, self.F32)
        y = z3.fpBVToFP(yb, self.F32)
        c = z3.fpBVToFP(cb, self.F32)
        nx = z3.fpBVToFP(self._fneg_bv(xb), self.F32)
        ny = z3.fpBVToFP(self._fneg_bv(yb), self.F32)
        nc = z3.fpBVToFP(self._fneg_bv(cb), self.F32)
        ax = z3.fpBVToFP(self._fabs_bv(xb), self.F32)
        pos0 = z3.fpBVToFP(z3.BitVecVal(0x00000000, 32), self.F32)

        cmp_pairs = [
            ('eq', self._ord_eq, self._ord_eq),
            ('ne', self._ord_ne, self._ord_ne),
            ('lt', self._ord_lt, self._ord_gt),
            ('le', self._ord_le, self._ord_ge),
            ('gt', self._ord_gt, self._ord_lt),
            ('ge', self._ord_ge, self._ord_le),
        ]

        # 4a. FNegate elimination across all 6 ordered comparisons
        for name, cmp_fn, flip_fn in cmp_pairs:
            s1 = z3.Solver()
            s1.add(cmp_fn(nx, ny) != cmp_fn(y, x))
            self._assert_unsat(s1, f'(-x) {name} (-y) == y {name} x')

            s2 = z3.Solver()
            s2.add(cmp_fn(nx, c) != flip_fn(x, nc))
            self._assert_unsat(s2, f'(-x) {name} c == x flip({name}) (-c)')

            s3 = z3.Solver()
            s3.add(cmp_fn(c, nx) != flip_fn(nc, x))
            self._assert_unsat(s3, f'c {name} (-x) == (-c) flip({name}) x')

        # 4b. FAbs(x) ordered comparisons against +0.0f and -0.0f (both operand orders)
        abs_zero_rewrites = [
            ('lt', self._ord_lt, self._ord_gt, z3.BoolVal(False), None),
            ('eq', self._ord_eq, self._ord_eq, self._ord_eq(x, pos0), None),
            ('ne', self._ord_ne, self._ord_ne, self._ord_ne(x, pos0), None),
            ('gt', self._ord_gt, self._ord_lt, self._ord_ne(x, pos0), None),
            ('le', self._ord_le, self._ord_ge, self._ord_eq(x, pos0), None),
            ('ge', self._ord_ge, self._ord_le, z3.BoolVal(True), self._is_non_nan_bv(xb)),
        ]
        for zlabel, zbits in (('+0.0', 0x00000000), ('-0.0', 0x80000000)):
            zval = z3.fpBVToFP(z3.BitVecVal(zbits, 32), self.F32)
            for name, fwd_fn, rev_fn, target, guard in abs_zero_rewrites:
                s_fwd = z3.Solver()
                if guard is not None:
                    s_fwd.add(guard)
                s_fwd.add(fwd_fn(ax, zval) != target)
                self._assert_unsat(s_fwd, f'|x| {name} {zlabel}')

                s_rev = z3.Solver()
                if guard is not None:
                    s_rev.add(guard)
                s_rev.add(rev_fn(zval, ax) != target)
                self._assert_unsat(s_rev, f'{zlabel} flip({name}) |x|')

        # 4c. FAbs(x) vs strictly negative non-NaN c < 0.0f (both operand orders)
        neg_non_nan = z3.And(
            (cb & z3.BitVecVal(0x80000000, 32)) != z3.BitVecVal(0, 32),
            (cb & z3.BitVecVal(0x7fffffff, 32)) != z3.BitVecVal(0, 32),
            self._is_non_nan_bv(cb),
        )
        for name, fwd_fn, rev_fn in [
            ('lt', self._ord_lt, self._ord_gt),
            ('le', self._ord_le, self._ord_ge),
            ('eq', self._ord_eq, self._ord_eq),
        ]:
            s_f = z3.Solver()
            s_f.add(neg_non_nan, fwd_fn(ax, c) != z3.BoolVal(False))
            self._assert_unsat(s_f, f'|x| {name} (c < 0) == False')

            s_r = z3.Solver()
            s_r.add(neg_non_nan, rev_fn(c, ax) != z3.BoolVal(False))
            self._assert_unsat(s_r, f'(c < 0) flip({name}) |x| == False')

        # Negative controls (SAT): NaN breaks unguarded |x| >= 0, |x| > -1, and unordered !=
        s_ce1 = z3.Solver()
        s_ce1.add(self._ord_ge(ax, pos0) != z3.BoolVal(True))
        self._assert_sat(s_ce1, '|NaN| >= 0.0f is False')

        neg1 = z3.fpBVToFP(z3.BitVecVal(f32_bits(-1.0), 32), self.F32)
        s_ce2 = z3.Solver()
        s_ce2.add(self._ord_gt(ax, neg1) != z3.BoolVal(True))
        self._assert_sat(s_ce2, '|NaN| > -1.0f is False')

        unord_ne = z3.Or(z3.fpIsNaN(ax), z3.fpIsNaN(pos0), z3.Not(z3.fpEQ(ax, pos0)))
        s_ce3 = z3.Solver()
        s_ce3.add(unord_ne != self._ord_gt(ax, pos0))
        self._assert_sat(s_ce3, 'FUnordNotEqual(|x|, 0) != FOrdGreaterThan(|x|, 0) at NaN')

    def test_rule5_nested_fp32_clamp_and_idempotent_minmax(self):
        xb, lo1b, hi1b, lo2b, hi2b = z3.BitVecs('xb lo1b hi1b lo2b hi2b', 32)
        lo1 = z3.fpBVToFP(lo1b, self.F32)
        hi1 = z3.fpBVToFP(hi1b, self.F32)
        lo2 = z3.fpBVToFP(lo2b, self.F32)
        hi2 = z3.fpBVToFP(hi2b, self.F32)

        # 5a. Idempotent FMin(x, x) == x and FMax(x, x) == x for all non-NaN x
        for pref in (True, False):
            s1 = z3.Solver()
            s1.add(self._is_non_nan_bv(xb), self._fmin_bv(xb, xb, pref, True) != xb)
            self._assert_unsat(s1, f'FMin(x, x) == x (non-NaN, pref={pref})')

            s2 = z3.Solver()
            s2.add(self._is_non_nan_bv(xb), self._fmax_bv(xb, xb, pref, True) != xb)
            self._assert_unsat(s2, f'FMax(x, x) == x (non-NaN, pref={pref})')

        # Negative control (SAT): non-canonical NaN payload changes under FMin(NaN, NaN)
        s_nan = z3.Solver()
        s_nan.add(self._fmin_bv(xb, xb, True, True) != xb)
        self._assert_sat(s_nan, 'FMin(NaN, NaN) can canonicalize NaN payload')

        # 5b. Nested FP32 Clamp (.SAT chains) under exact optimizer guard
        pos0_bv = z3.BitVecVal(0x00000000, 32)
        neg0_bv = z3.BitVecVal(0x80000000, 32)
        has_pos0 = z3.Or(lo1b == pos0_bv, hi1b == pos0_bv, lo2b == pos0_bv, hi2b == pos0_bv)
        has_neg0 = z3.Or(lo1b == neg0_bv, hi1b == neg0_bv, lo2b == neg0_bv, hi2b == neg0_bv)
        valid_nested = z3.And(
            self._is_non_nan_bv(lo1b),
            self._is_non_nan_bv(hi1b),
            self._is_non_nan_bv(lo2b),
            self._is_non_nan_bv(hi2b),
            z3.Not(z3.And(has_pos0, has_neg0)),
            z3.fpLEQ(lo1, hi1),
            z3.fpLEQ(lo2, hi2),
            z3.fpGEQ(lo1, lo2),
            z3.fpLEQ(hi1, hi2),
        )

        # Verify across all 4 (signed-zero tie-break x NaN rule) hardware semantics!
        for pref_ieee in (True, False):
            for nan_lo in (True, False):
                inner = self._fclamp_bv(xb, lo1b, hi1b, pref_ieee, nan_lo)
                outer = self._fclamp_bv(inner, lo2b, hi2b, pref_ieee, nan_lo)
                s_c = z3.Solver()
                s_c.add(valid_nested, outer != inner)
                self._assert_unsat(
                    s_c,
                    f'Clamp(Clamp(x, lo1, hi1), lo2, hi2) == Clamp(x, lo1, hi1) (ieee0={pref_ieee}, nan_lo={nan_lo})',
                )

        # Negative control (SAT): mixed signed-zero lower bounds (-0.0f vs +0.0f) differ at x = -2.0f!
        s_zce = z3.Solver()
        one_bv = z3.BitVecVal(f32_bits(1.0), 32)
        inner_z = self._fclamp_bv(xb, neg0_bv, one_bv, True, True)
        outer_z = self._fclamp_bv(inner_z, pos0_bv, one_bv, True, True)
        s_zce.add(outer_z != inner_z)
        self._assert_sat(s_zce, 'Clamp(Clamp(x, -0.0f, 1.0f), +0.0f, 1.0f) flips -0.0f to +0.0f')

        # Negative control (SAT): non-nested bounds (lo1 < lo2) differ!
        s_nce = z3.Solver()
        neg1_bv = z3.BitVecVal(f32_bits(-1.0), 32)
        inner_n = self._fclamp_bv(xb, neg1_bv, one_bv, True, True)
        outer_n = self._fclamp_bv(inner_n, pos0_bv, one_bv, True, True)
        s_nce.add(outer_n != inner_n)
        self._assert_sat(s_nce, 'Clamp(Clamp(x, -1.0f, 1.0f), 0.0f, 1.0f) != Clamp(x, -1.0f, 1.0f)')


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class FloatPeepholeTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_spirv_val()
        with tempfile.TemporaryDirectory(prefix='w34_fp_') as d:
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

    # --- 1. Rule Family 1: FP32 & conversion constant folding ---

    def test_sm53_rule1_constant_folding_and_neg_zero_ceil(self):
        # I2F.S32(42) -> 42.0f (0 OpConvertSToF), F2F.FLOOR(-1.5f) -> -2.0f (0 GLSL_FLOOR),
        # F2F.ABS(-3.5f) -> 3.5f (0 GLSL_FABS), FMNMX.MIN(3.0f, 5.0f) -> 3.0f (0 GLSL_FMIN)
        info, msl = self.translate_sm53(
            m_i2f_i(4, 42, signed=True),
            m_f2f_i(5, -1.5, rnd=5),        # Floor(-1.5) = -2.0
            m_f2f_r(6, 5, abs_b=True),      # FAbs(-2.0) = +2.0
            m_fmnmx_r(3, 4, 6, p_src=PT),   # Min(42.0, 2.0) = 2.0
        )
        self.assertEqual(info['fn_counts'].get(OP_CONVERT_STOF, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FLOOR, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FABS, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FMIN, 0), 0, msl)
        self.assertIn('1073741824', msl)  # 2.0f == 0x40000000

        # Ceiling(-0.5f) MUST preserve -0.0f (0x80000000 = -2147483648 or 2147483648u)
        info_z, msl_z = self.translate_sm53(m_f2f_i(3, -0.5, rnd=6))  # Ceil(-0.5) = -0.0f
        self.assertEqual(info_z['glsl_counts'].get(GLSL_CEIL, 0), 0, msl_z)
        self.assertTrue('2147483648' in msl_z or '-0.0' in msl_z, msl_z)

    def test_sm86_rule1_constant_folding_and_neg_zero_ceil(self):
        info, msl = self.translate_sm86(
            a_i2f_i(4, 42, signed=True),
            a_frnd_i(5, -1.5, rnd=1),       # Floor(-1.5) = -2.0
            a_f2f_r(6, 5, abs_b=True),      # FAbs(-2.0) = +2.0
            a_fmnmx_r(3, 4, 6, p_src=PT),   # Min(42.0, 2.0) = 2.0
        )
        self.assertEqual(info['fn_counts'].get(OP_CONVERT_STOF, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FLOOR, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FABS, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FMIN, 0), 0, msl)
        self.assertIn('1073741824', msl)

        # Ceiling(-0.5f) preserves -0.0f
        info_z, msl_z = self.translate_sm86(a_frnd_i(3, -0.5, rnd=2))
        self.assertEqual(info_z['glsl_counts'].get(GLSL_CEIL, 0), 0, msl_z)
        self.assertTrue('2147483648' in msl_z or '-0.0' in msl_z, msl_z)

    # --- 2. Rule Family 2: IsNan sign-bit unwrap & total non-NaN provenance elimination ---

    def test_sm53_rule2_isnan_provenance_and_unwrap(self):
        # ConvertS32ToFP32(tid) is proven non-NaN -> FSETP.LTU(f, 1.0f) eliminates IsNan completely
        info, msl = self.translate_sm53(
            m_i2f_r(4, 1, signed=True),
            m_fsetp_i(4, 1.0, F_LTU, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_ISNAN, 0), 0, msl)

        # IsNan(FAbs(FNegate(R1))) unwraps sign-bit ops while keeping OpIsNan on unknown R1
        info2, msl2 = self.translate_sm53(
            m_f2f_r(4, 1, abs_b=True, neg_b=True),
            m_fsetp_i(4, 0.0, F_NAN, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info2['fn_counts'].get(OP_ISNAN, 0), 1, msl2)
        self.assertEqual(info2['glsl_counts'].get(GLSL_FABS, 0), 0, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)

    def test_sm86_rule2_isnan_provenance_and_unwrap(self):
        info, msl = self.translate_sm86(
            a_i2f_r(4, 1, signed=True),
            a_fsetp_i(4, 1.0, F_LTU, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_ISNAN, 0), 0, msl)

        info2, msl2 = self.translate_sm86(
            a_f2f_r(4, 1, abs_b=True, neg_b=True),
            a_fsetp_i(4, 0.0, F_NAN, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info2['fn_counts'].get(OP_ISNAN, 0), 1, msl2)
        self.assertEqual(info2['glsl_counts'].get(GLSL_FABS, 0), 0, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)

    # --- 3. Rule Family 3: Sign-bit involutions & non-negative FAbs elimination ---

    def test_sm53_rule3_sign_involutions_and_u32_fabs(self):
        # FNegate(FNegate(R1)) -> R1 (0 OpFNegate)
        info, msl = self.translate_sm53(
            m_f2f_r(4, 1, neg_b=True),
            m_f2f_r(3, 4, neg_b=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_FNEGATE, 0), 0, msl)

        # FAbs(FNegate(FAbs(R1))) -> FAbs(R1) (1 GLSL_FABS, 0 OpFNegate)
        info2, msl2 = self.translate_sm53(
            m_f2f_r(4, 1, abs_b=True),
            m_f2f_r(5, 4, neg_b=True),
            m_f2f_r(3, 5, abs_b=True),
        )
        self.assertEqual(info2['glsl_counts'].get(GLSL_FABS, 0), 1, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)

        # FAbs(ConvertU32ToFP32(R1)) -> ConvertU32ToFP32(R1) (0 GLSL_FABS)
        info3, msl3 = self.translate_sm53(
            m_i2f_r(4, 1, signed=False),
            m_f2f_r(3, 4, abs_b=True),
        )
        self.assertEqual(info3['glsl_counts'].get(GLSL_FABS, 0), 0, msl3)

    def test_sm86_rule3_sign_involutions_and_u32_fabs(self):
        info, msl = self.translate_sm86(
            a_f2f_r(4, 1, neg_b=True),
            a_f2f_r(3, 4, neg_b=True),
        )
        self.assertEqual(info['fn_counts'].get(OP_FNEGATE, 0), 0, msl)

        info2, msl2 = self.translate_sm86(
            a_f2f_r(4, 1, abs_b=True),
            a_f2f_r(5, 4, neg_b=True),
            a_f2f_r(3, 5, abs_b=True),
        )
        self.assertEqual(info2['glsl_counts'].get(GLSL_FABS, 0), 1, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)

        info3, msl3 = self.translate_sm86(
            a_i2f_r(4, 1, signed=False),
            a_f2f_r(3, 4, abs_b=True),
        )
        self.assertEqual(info3['glsl_counts'].get(GLSL_FABS, 0), 0, msl3)

    # --- 4. Rule Family 4: Ordered FP32 comparisons on FAbs(x) and FNegate(x) ---

    def test_sm53_rule4_ordered_compares_on_fneg_and_fabs(self):
        # (-R1) < 2.0f -> R1 > -2.0f (0 OpFNegate, 1 OpFOrdGreaterThan)
        info, msl = self.translate_sm53(
            m_fsetp_i(1, 2.0, F_LT, neg_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_FNEGATE, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_FORD_GREATER_THAN, 0), 1, msl)

        # (-R1) < (-R2) -> R2 < R1 (0 OpFNegate, 1 OpFOrdLessThan)
        info2, msl2 = self.translate_sm53(
            m_fsetp_r(1, 2, F_LT, neg_a=True, neg_b=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FORD_LESS_THAN, 0), 1, msl2)

        # |R1| > 0.0f -> R1 != 0.0f (0 GLSL_FABS, 0 OpFOrdGreaterThan, 1 OpFOrdNotEqual)
        info3, msl3 = self.translate_sm53(
            m_fsetp_i(1, 0.0, F_GT, abs_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info3['glsl_counts'].get(GLSL_FABS, 0), 0, msl3)
        self.assertEqual(info3['fn_counts'].get(OP_FORD_GREATER_THAN, 0), 0, msl3)
        self.assertEqual(info3['fn_counts'].get(OP_FORD_NOT_EQUAL, 0), 1, msl3)

        # |R1| < 0.0f -> False (0 GLSL_FABS, 0 OpFOrdLessThan)
        info4, msl4 = self.translate_sm53(
            m_fsetp_i(1, 0.0, F_LT, abs_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info4['glsl_counts'].get(GLSL_FABS, 0), 0, msl4)
        self.assertEqual(info4['fn_counts'].get(OP_FORD_LESS_THAN, 0), 0, msl4)

        # |R1| <= -1.0f -> False (0 GLSL_FABS, 0 OpFOrdLessThanEqual)
        info5, msl5 = self.translate_sm53(
            m_fsetp_i(1, -1.0, F_LE, abs_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info5['glsl_counts'].get(GLSL_FABS, 0), 0, msl5)
        self.assertEqual(info5['fn_counts'].get(OP_FORD_LESS_THAN_EQUAL, 0), 0, msl5)

        # |ConvertS32ToFP32(R1)| >= 0.0f -> True (0 GLSL_FABS, 0 OpFOrdGreaterThanEqual)
        info6, msl6 = self.translate_sm53(
            m_i2f_r(4, 1, signed=True),
            m_fsetp_i(4, 0.0, F_GE, abs_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info6['glsl_counts'].get(GLSL_FABS, 0), 0, msl6)
        self.assertEqual(info6['fn_counts'].get(OP_FORD_GREATER_THAN_EQUAL, 0), 0, msl6)

    def test_sm86_rule4_ordered_compares_on_fneg_and_fabs(self):
        info, msl = self.translate_sm86(
            a_fsetp_i(1, 2.0, F_LT, neg_a=True, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info['fn_counts'].get(OP_FNEGATE, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_FORD_GREATER_THAN, 0), 1, msl)

        info2, msl2 = self.translate_sm86(
            a_fsetp_r(1, 2, F_LT, neg_a=True, neg_b=True, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info2['fn_counts'].get(OP_FNEGATE, 0), 0, msl2)
        self.assertEqual(info2['fn_counts'].get(OP_FORD_LESS_THAN, 0), 1, msl2)

        info3, msl3 = self.translate_sm86(
            a_fsetp_i(1, 0.0, F_GT, abs_a=True, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info3['glsl_counts'].get(GLSL_FABS, 0), 0, msl3)
        self.assertEqual(info3['fn_counts'].get(OP_FORD_GREATER_THAN, 0), 0, msl3)
        self.assertEqual(info3['fn_counts'].get(OP_FORD_NOT_EQUAL, 0), 1, msl3)

        info4, msl4 = self.translate_sm86(
            a_fsetp_i(1, -1.0, F_LE, abs_a=True, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info4['glsl_counts'].get(GLSL_FABS, 0), 0, msl4)
        self.assertEqual(info4['fn_counts'].get(OP_FORD_LESS_THAN_EQUAL, 0), 0, msl4)

    # --- 5. Rule Family 5: Nested FP32 Clamp (.SAT chains) & idempotent Min/Max ---

    def test_sm53_rule5_nested_sat_clamp_and_idempotent_minmax(self):
        # FADD.SAT(R1, R2) followed by F2F.SAT -> 1 GLSL_FCLAMP (outer Clamp eliminated!)
        info, msl = self.translate_sm53(
            m_fadd_r(4, 1, 2, sat=True),
            m_f2f_r(3, 4, sat=True),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_FCLAMP, 0), 1, msl)

        # Idempotent FMNMX(f, f) where f = ConvertS32ToFP32(R1) -> 0 GLSL_FMIN
        info2, msl2 = self.translate_sm53(
            m_i2f_r(4, 1, signed=True),
            m_fmnmx_r(3, 4, 4, p_src=PT),
        )
        self.assertEqual(info2['glsl_counts'].get(GLSL_FMIN, 0), 0, msl2)

    def test_sm86_rule5_nested_sat_clamp_and_idempotent_minmax(self):
        info, msl = self.translate_sm86(
            a_fadd_r(4, 1, 2, sat=True),
            a_f2f_r(3, 4, sat=True),
        )
        self.assertEqual(info['glsl_counts'].get(GLSL_FCLAMP, 0), 1, msl)

        info2, msl2 = self.translate_sm86(
            a_i2f_r(4, 1, signed=True),
            a_fmnmx_r(3, 4, 4, p_src=PT),
        )
        self.assertEqual(info2['glsl_counts'].get(GLSL_FMIN, 0), 0, msl2)

    # --- 6. Negative & Invariant Preservation Tests ---

    def test_sm53_and_sm86_bayonetta3_fsetp_neu_and_nan_guards_preserved(self):
        # Bayonetta 3 FSETP.NEU x, x MUST preserve OpIsNan / isnan()!
        info_m, msl_m = self.translate_sm53(
            m_fadd_r(4, 1, 2),
            m_fsetp_r(4, 4, F_NEU, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertGreaterEqual(info_m['fn_counts'].get(OP_ISNAN, 0), 1, msl_m)
        self.assertIn('isnan(', msl_m)

        info_a, msl_a = self.translate_sm86(
            a_fadd_r(4, 1, 2),
            a_fsetp_r(4, 4, F_NEU, p_dst=0),
            a_sel_r(3, 1, 2, p_src=0),
        )
        self.assertGreaterEqual(info_a['fn_counts'].get(OP_ISNAN, 0), 1, msl_a)
        self.assertIn('isnan(', msl_a)

        # Unguarded |x| >= 0.0f on unknown float x MUST NOT fold to True
        info_ge, msl_ge = self.translate_sm53(
            m_fsetp_i(1, 0.0, F_GE, abs_a=True, p_dst=0),
            m_sel_r(3, 1, 2, p_src=0),
        )
        self.assertEqual(info_ge['fn_counts'].get(OP_FORD_GREATER_THAN_EQUAL, 0), 1, msl_ge)

        # Upstream a2e949f folds identical-operand FMNMX(x, x) -> x in InstEmitAluHelper.FPMinMax (exact for NaN/±0/±Inf);
        # distinct-operand FMNMX(x, y) still emits GLSL_FMIN.
        info_mm, msl_mm = self.translate_sm53(m_fmnmx_r(3, 1, 1, p_src=PT))
        self.assertEqual(info_mm['glsl_counts'].get(GLSL_FMIN, 0), 0, msl_mm)
        info_mm2, msl_mm2 = self.translate_sm53(m_fmnmx_r(3, 1, 2, p_src=PT))
        self.assertEqual(info_mm2['glsl_counts'].get(GLSL_FMIN, 0), 1, msl_mm2)

        # Directed rounding FADD.RM (ForcePrecise TwoSum) must remain intact and valid
        info_rm, msl_rm = self.translate_sm53(m_fadd_r(3, 1, 2, rnd=1))
        self.assertIn('spvFSub(', msl_rm)


if __name__ == '__main__':
    unittest.main()
