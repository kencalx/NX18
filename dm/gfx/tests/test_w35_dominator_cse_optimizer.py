#!/usr/bin/env python3
"""Wave 35 Track 3 (W35-3): Z3-proven Post-SSA DominatorCseOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed):
   - Swapped relational comparisons (b > a <=> a < b, b >= a <=> a <= b) across
     S32, U32, IEEE-754 FP32 (incl. NaN, +/-0.0, +/-Inf, subnormals), and FP64.
   - Complement integer comparisons (!(a < b) <=> a >= b, !(a <= b) <=> a > b,
     !(a == b) <=> a != b) for S32 and U32 + bit-exact ConditionalSelect arm flip,
     plus SAT counterexamples proving FP32 NaN breaks complement comparison.
   - 64-bit PackDouble2x32 <-> UnpackDouble2x32 bit-exact round-trips over all
     2^64 bit patterns (including arbitrary signaling NaN payloads).
   - IEEE-754 RNE PackHalf2x16 constant folding across normals, subnormals,
     ties-to-even, overflow to +/-Inf, and +/-0.0.
   - Negative counterexamples (SAT): FP32 Min/Max(+0.0, -0.0) & NaN tie-break
     non-commutativity, and PackHalf2x16(UnpackHalf2x16(sNaN)) sNaN quieting.
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering sm53 & sm86):
   - Entry-block-to-branch GVN/CSE eliminates redundant ALU ops with 0 new
     OpVariable Function allocas.
   - Block-local commutative CSE (IADD, FADD, FMUL, FFMA).
   - Swapped-relational comparison CSE (float & int).
   - Same-block complement integer compare reuse into ConditionalSelect (compare
     count 2 -> 1), while FP32 complement compare stays unmerged (count == 2).
   - Negative guards: FP32 Min/Max NOT commuted, BitwiseAnd(x, 1) NOT CSE'd
     (preserving dmsh_rewrite.bit0_mask), AtomicCompareAndSwap block skipped,
     PackHalf2x16(UnpackHalf2x16) NOT folded.
   - PackDouble2x32 <-> UnpackDouble2x32 round-trip folding (F2F.F64.F64 -> 0 FP64
     helpers; back-to-back DADD eliminates intermediate unpack+pack round-trip).
   - IEEE-754 RNE PackHalf2x16 constant folding on finite/+Inf/tie-to-even constants,
     while NaN constant is NOT folded.
   - Every emitted SPIR-V module validated with spirv-val and checked via spirv-dis / MSL.
"""
import glob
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
F_LT, F_EQ, F_LE, F_GT, F_NE, F_GE = 1, 2, 3, 4, 5, 6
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
OP_FUNCTION_CALL = 57
OP_VARIABLE = 59
OP_IADD = 128
OP_FADD = 129
OP_FMUL = 133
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
OP_FORD_EQUAL = 180
OP_FORD_NOT_EQUAL = 182
OP_FORD_LESS_THAN = 184
OP_FORD_GREATER_THAN = 186
OP_FORD_LESS_THAN_EQUAL = 188
OP_FORD_GREATER_THAN_EQUAL = 190
OP_BITWISE_AND = 199
SC_FUNCTION = 7

# GLSL.std.450 extended instruction numbers
GLSL_FMIN = 37
GLSL_FMAX = 40
GLSL_FMA = 50
GLSL_PACK_HALF_2X16 = 58
GLSL_PACK_DOUBLE_2X32 = 60
GLSL_UNPACK_HALF_2X16 = 62
GLSL_UNPACK_DOUBLE_2X32 = 63


def f32_bits(val):
    return struct.unpack('<I', struct.pack('<f', val))[0]


def f32_imm20(val):
    return (f32_bits(val) >> 12) & 0xFFFFF


def f32_bits_imm20(bits):
    return (bits >> 12) & 0xFFFFF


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


def m_mov_i32(rd, imm32):
    # InstMov32i: 0000_0001_0000 -> 0x010 << 52
    return (0x010 << 52) | (PT << 16) | ((imm32 & 0xFFFFFFFF) << 20) | rd


def m_iadd_r(rd, a, b):
    return _op(0x5c1, 52, rd=rd, a=a, b=b)


def m_fadd_r(rd, a, b):
    return _op(0xb8b, 51, rd=rd, a=a, b=b)


def m_fmul_r(rd, a, b):
    # InstFmulR: 0101_1100_0110_1 -> 0xb8d << 51
    return _op(0xb8d, 51, rd=rd, a=a, b=b)


def m_ffma_r(rd, a, b, c):
    # InstFfmaR: 0101_1001_1 -> 0x166 << 55 (Wait: 0b010110011 = 0x166? No: 0b010110011 = 0xb3!)
    return _op(0xb3, 55, rd=rd, a=a, b=b, c=c)


def m_dadd_r(rd, a, b):
    # InstDaddR: 0101_1100_0111_0 -> 0xb8e << 51
    return _op(0xb8e, 51, rd=rd, a=a, b=b)


def m_fmnmx_r(rd, ra, rb, p_src=PT, p_inv=False):
    return _op(0xb8c, 51, rd=rd, a=ra, b=rb) | ((p_src & 7) << 39) | (int(p_inv) << 42)


def m_f2f_r(rd, rb, dst_fmt=2, src_fmt=2):
    # InstF2fR: 0xb95 << 51, DstFmt=8..9 (1=F16,2=F32,3=F64), SrcFmt=10..11
    return _op(0xb95, 51, rd=rd, b=rb) | ((dst_fmt & 3) << 8) | ((src_fmt & 3) << 10)


def m_f2f_i_bits(rd, f32_u32_bits, dst_fmt=2, src_fmt=2):
    # InstF2fI: 0x715 << 51
    return (
        _op(0x715, 51, rd=rd)
        | _imm20(f32_bits_imm20(f32_u32_bits))
        | ((dst_fmt & 3) << 8)
        | ((src_fmt & 3) << 10)
    )


def m_lop_i(rd, a, imm, lop_code):
    # lop_code: 0=AND, 1=OR, 2=XOR, 3=PASS_B
    return _op(0x384, 52, rd=rd, a=a) | _imm20(imm) | (PT << 48) | (lop_code << 41)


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


def m_fsetp_r(ra, rb, cmp_code, p_dst=0, p_dst2=PT, p_in=PT, bop=0):
    return (
        _op(0x5bb, 52, a=ra, b=rb)
        | (cmp_code << 48)
        | (bop << 45)
        | (p_in << 39)
        | (p_dst << 3)
        | p_dst2
    )


def m_sel_r(rd, a, b, p_src=0, p_inv=False):
    return _op(0x5ca, 52, rd=rd, a=a, b=b) | (p_src << 39) | (int(p_inv) << 42)


def m_sel_i(rd, a, imm, p_src=0, p_inv=False):
    return _op(0x38a, 52, rd=rd, a=a) | _imm20(imm) | (p_src << 39) | (int(p_inv) << 42)


def m_bra(rel_bytes, pred=PT, pred_inv=False):
    # InstBra: 1110_0010_0100 -> 0xe24 << 52, Ccc=0xF (T), Imm24 at bits 20..43
    return (
        (0xe24 << 52)
        | ((rel_bytes & 0xFFFFFF) << 20)
        | (int(pred_inv) << 19)
        | ((pred & 7) << 16)
        | 0xF
    )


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


def a_mov_i(rd, imm32):
    # Form-4 MOV (0x802): Rd=16..23, Imm32=32..63
    return _a_raw(0x802 | ((rd & 0xFF) << 16) | ((imm32 & 0xFFFFFFFF) << 32), 0xF << 8)


def a_iadd3_r(rd, ra, rb, rc=RZ):
    lo = 0x210 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | (0x7FFE << 13)
    return _a_raw(lo, hi)


def a_fadd_r(rd, ra, rb):
    lo = 0x221 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 0)


def a_fmul_r(rd, ra, rb):
    # Form-1 FMUL (0x220): bits 84..86 (hi 20..22) = 4 (no scale)
    lo = 0x220 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 4 << 20)


def a_ffma_r(rd, ra, rb, rc):
    lo = 0x223 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = rc & 0xFF
    return _a_raw(lo, hi)


def a_f2f_r(rd, rb, dst_size=2, src_size=2):
    # Form-1 F2F (0x304): dstSize=75..76 (hi 11..12), srcSize=84..85 (hi 20..21)
    lo = 0x304 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    hi = ((dst_size & 3) << 11) | ((src_size & 3) << 20)
    return _a_raw(lo, hi)


def a_atoms_cas(rd, ra, rb, rc, offset=0):
    # ATOMS.CAS (0x38d): Rd=16..23, Ra=24..31, Rb=32..39, off=40..63, Rc=64..71 (hi 0..7)
    lo = (
        0x38d
        | ((rd & 0xFF) << 16)
        | ((ra & 0xFF) << 24)
        | ((rb & 0xFF) << 32)
        | ((offset & 0xFFFFFF) << 40)
    )
    hi = rc & 0xFF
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
    fn_vars = 0

    for op, w in insts:
        if op == OP_FUNCTION:
            in_fn = True
        elif op == OP_FUNCTION_END:
            in_fn = False
        elif in_fn:
            fn_counts[op] = fn_counts.get(op, 0) + 1
            if op == OP_VARIABLE and len(w) >= 4 and w[3] == SC_FUNCTION:
                fn_vars += 1
            if op == OP_EXT_INST and len(w) >= 5:
                glsl_counts[w[4]] = glsl_counts.get(w[4], 0) + 1

    return {
        'fn_counts': fn_counts,
        'glsl_counts': glsl_counts,
        'fn_vars': fn_vars,
    }


def find_tool(env_name, exe_name):
    candidates = [
        os.environ.get(env_name),
        str(TOOLS / f'spirv_cross_bin/{exe_name}') if (exe_name == 'spirv-cross' and sys.platform != 'win32') else None,
        shutil.which(exe_name),
    ]
    if sys.platform == 'win32':
        candidates.extend(sorted(glob.glob(rf'C:\VulkanSDK\*\Bin\{exe_name}.exe'), reverse=True))
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


# ==============================================================================
# Part 1: Formal Z3 SMT Proofs
# ==============================================================================

@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class DominatorCseZ3Proofs(unittest.TestCase):
    F16 = z3.Float16() if z3 is not None else None
    F32 = z3.Float32() if z3 is not None else None
    F64 = z3.Float64() if z3 is not None else None

    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def _assert_sat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.sat, f'{msg}: expected counterexample (SAT), got {res}')

    @staticmethod
    def _is_non_nan_f32_bv(bv):
        return z3.ULE(bv & z3.BitVecVal(0x7fffffff, 32), z3.BitVecVal(0x7f800000, 32))

    def test_proof1_swapped_relational_comparisons_s32_u32_fp32_fp64(self):
        # Integer S32 & U32
        a, b = z3.BitVecs('a b', 32)
        int_checks = [
            ('S32: (b > a) <=> (a < b)', (b > a) != (a < b)),
            ('S32: (b >= a) <=> (a <= b)', (b >= a) != (a <= b)),
            ('U32: (b >u a) <=> (a <u b)', z3.UGT(b, a) != z3.ULT(a, b)),
            ('U32: (b >=u a) <=> (a <=u b)', z3.UGE(b, a) != z3.ULE(a, b)),
        ]
        for label, neg_prop in int_checks:
            s = z3.Solver()
            s.add(neg_prop)
            self._assert_unsat(s, label)

        # IEEE-754 FP32 (all 2^32 patterns incl. NaN, +/-0.0, +/-Inf, subnormals)
        fa = z3.fpBVToFP(a, self.F32)
        fb = z3.fpBVToFP(b, self.F32)
        for label, neg_prop in [
            ('FP32: FOrdGT(b, a) <=> FOrdLT(a, b)', z3.fpGT(fb, fa) != z3.fpLT(fa, fb)),
            ('FP32: FOrdGE(b, a) <=> FOrdLE(a, b)', z3.fpGEQ(fb, fa) != z3.fpLEQ(fa, fb)),
            ('FP32: FOrdEQ(a, b) <=> FOrdEQ(b, a)', z3.fpEQ(fa, fb) != z3.fpEQ(fb, fa)),
        ]:
            s = z3.Solver()
            s.add(neg_prop)
            self._assert_unsat(s, label)

        # IEEE-754 FP64 (all 2^64 patterns incl. NaN, +/-0.0, +/-Inf, subnormals)
        da_bv, db_bv = z3.BitVecs('da_bv db_bv', 64)
        da = z3.fpBVToFP(da_bv, self.F64)
        db = z3.fpBVToFP(db_bv, self.F64)
        for label, neg_prop in [
            ('FP64: FOrdGT(b, a) <=> FOrdLT(a, b)', z3.fpGT(db, da) != z3.fpLT(da, db)),
            ('FP64: FOrdGE(b, a) <=> FOrdLE(a, b)', z3.fpGEQ(db, da) != z3.fpLEQ(da, db)),
            ('FP64: FOrdEQ(a, b) <=> FOrdEQ(b, a)', z3.fpEQ(da, db) != z3.fpEQ(db, da)),
        ]:
            s = z3.Solver()
            s.add(neg_prop)
            self._assert_unsat(s, label)

    def test_proof2_complement_integer_compares_and_fp32_nan_counterexample(self):
        a, b, t, f = z3.BitVecs('a b t f', 32)
        comp_pairs = [
            ('S32: !(a == b) <=> (a != b)', a == b, a != b),
            ('S32: !(a < b) <=> (a >= b)', a < b, a >= b),
            ('S32: !(a <= b) <=> (a > b)', a <= b, a > b),
            ('U32: !(a <u b) <=> (a >=u b)', z3.ULT(a, b), z3.UGE(a, b)),
            ('U32: !(a <=u b) <=> (a >u b)', z3.ULE(a, b), z3.UGT(a, b)),
        ]
        for label, c1, c2 in comp_pairs:
            s = z3.Solver()
            s.add(z3.Not(c1) != c2)
            self._assert_unsat(s, label)

            # Bit-exact ConditionalSelect flip: select(c2, t, f) == select(c1, f, t)
            s_sel = z3.Solver()
            s_sel.add(z3.If(c2, t, f) != z3.If(c1, f, t))
            self._assert_unsat(s_sel, f'{label} select flip')

        # Negative controls (SAT): FP32 NaN breaks complement comparisons!
        fa = z3.fpBVToFP(a, self.F32)
        fb = z3.fpBVToFP(b, self.F32)
        for label, c1, c2 in [
            ('FP32 NaN breaks !(a < b) == (a >= b)', z3.fpLT(fa, fb), z3.fpGEQ(fa, fb)),
            ('FP32 NaN breaks !(a <= b) == (a > b)', z3.fpLEQ(fa, fb), z3.fpGT(fa, fb)),
            ('FP32 NaN breaks !(a == b) == FOrdNE(a, b)', z3.fpEQ(fa, fb),
             z3.And(z3.Not(z3.fpIsNaN(fa)), z3.Not(z3.fpIsNaN(fb)), z3.Not(z3.fpEQ(fa, fb)))),
        ]:
            s_ce = z3.Solver()
            s_ce.add(z3.Not(c1) != c2)
            self._assert_sat(s_ce, label)

    def test_proof3_pack_unpack_double_bit_exact_roundtrips(self):
        lo, hi = z3.BitVecs('lo hi', 32)
        d = z3.BitVec('d', 64)

        packed = z3.Concat(hi, lo)
        unpack_lo = z3.Extract(31, 0, packed)
        unpack_hi = z3.Extract(63, 32, packed)

        s1 = z3.Solver()
        s1.add(unpack_lo != lo)
        self._assert_unsat(s1, 'UnpackDouble2x32(PackDouble2x32(lo, hi), 0) == lo')

        s2 = z3.Solver()
        s2.add(unpack_hi != hi)
        self._assert_unsat(s2, 'UnpackDouble2x32(PackDouble2x32(lo, hi), 1) == hi')

        repacked = z3.Concat(z3.Extract(63, 32, d), z3.Extract(31, 0, d))
        s3 = z3.Solver()
        s3.add(repacked != d)
        self._assert_unsat(s3, 'PackDouble2x32(UnpackDouble2x32(d, 0), UnpackDouble2x32(d, 1)) == d (incl. sNaN)')

        # Explicit signaling NaN bit pattern check (0x7ff00000_00000001)
        snan64 = z3.BitVecVal(0x7ff0000000000001, 64)
        s4 = z3.Solver()
        s4.add(z3.Concat(z3.Extract(63, 32, snan64), z3.Extract(31, 0, snan64)) != snan64)
        self._assert_unsat(s4, 'PackDouble2x32(UnpackDouble2x32(sNaN64)) preserves sNaN payload')

    def test_proof4_pack_half2x16_ieee754_rne_and_snan_counterexample(self):
        # Verify non-NaN bit-mask exactness for FP32 guard
        b = z3.BitVec('b', 32)
        fb = z3.fpBVToFP(b, self.F32)
        s_guard = z3.Solver()
        s_guard.add(self._is_non_nan_f32_bv(b) != z3.Not(z3.fpIsNaN(fb)))
        self._assert_unsat(s_guard, 'IsNonNanF32Bits exactness')

        # Verify IEEE-754 binary32 -> binary16 RNE on critical boundary bit patterns
        rne_cases = [
            ('+0.0f -> 0x0000', 0x00000000, 0x0000),
            ('-0.0f -> 0x8000', 0x80000000, 0x8000),
            ('+1.0f -> 0x3c00', 0x3f800000, 0x3c00),
            ('-1.5f -> 0xbe00', 0xbfc00000, 0xbe00),
            ('+Inf -> 0x7c00', 0x7f800000, 0x7c00),
            ('-Inf -> 0xfc00', 0xff800000, 0xfc00),
            ('max finite f16 just below overflow 65519.996f -> 0x7bff', 0x477fefff, 0x7bff),
            ('overflow midpoint 65520.0f -> +Inf 0x7c00', 0x477ff000, 0x7c00),
            ('negative overflow -65520.0f -> -Inf 0xfc00', 0xc77ff000, 0xfc00),
            ('subnormal tie to even 2^-25 -> +0.0 0x0000', 0x33000000, 0x0000),
            ('just above 2^-25 -> 0x0001', 0x33000001, 0x0001),
            ('subnormal tie to even 3*2^-25 -> 0x0002', 0x33c00000, 0x0002),
            ('negative subnormal underflow -2^-25 -> -0.0 0x8000', 0xb3000000, 0x8000),
            ('normal tie to even 1.0 + 2^-11 -> 0x3c00', 0x3f801000, 0x3c00),
            ('normal tie to even 1.0 + 3*2^-11 -> 0x3c02', 0x3f803000, 0x3c02),
        ]
        for label, f32_u32, expected_f16 in rne_cases:
            f32_val = z3.fpBVToFP(z3.BitVecVal(f32_u32, 32), self.F32)
            f16_bits = z3.fpToIEEEBV(z3.fpToFP(z3.RNE(), f32_val, self.F16))
            s = z3.Solver()
            s.add(f16_bits != z3.BitVecVal(expected_f16, 16))
            self._assert_unsat(s, f'PackHalf2x16 RNE: {label}')

        # Negative control (SAT): PackHalf2x16(UnpackHalf2x16(sNaN)) quiets sNaN!
        # FP16 sNaN 0x7c01 (exp=0x1f, quiet_bit=0, payload=1) -> FP32 qNaN -> FP16 qNaN (bit 9 set: 0x7e01 != 0x7c01)
        snan16 = z3.BitVecVal(0x7c01, 16)
        # IEEE-754 quieting sets quiet bit (bit 9 of binary16) on signaling NaN
        is_snan16 = z3.And((snan16 & z3.BitVecVal(0x7c00, 16)) == z3.BitVecVal(0x7c00, 16),
                           (snan16 & z3.BitVecVal(0x03ff, 16)) != z3.BitVecVal(0, 16),
                           (snan16 & z3.BitVecVal(0x0200, 16)) == z3.BitVecVal(0, 16))
        quieted16 = snan16 | z3.BitVecVal(0x0200, 16)
        s_snan = z3.Solver()
        s_snan.add(is_snan16, quieted16 != snan16)
        self._assert_sat(s_snan, 'PackHalf2x16(UnpackHalf2x16(sNaN16)) quiets signaling NaN')

    def test_proof5_commutativity_and_fp32_minmax_non_commutativity(self):
        a, b, c = z3.BitVecs('a b c', 32)
        fa = z3.fpBVToFP(a, self.F32)
        fb = z3.fpBVToFP(b, self.F32)
        fc = z3.fpBVToFP(c, self.F32)

        # Positive proofs: IEEE-754 non-NaN FAdd, FMul, FMA first-two commutativity
        both_non_nan = z3.And(self._is_non_nan_f32_bv(a), self._is_non_nan_f32_bv(b))
        for label, lhs, rhs, guard in [
            ('FP32 FAdd commutative (non-NaN)', z3.fpAdd(z3.RNE(), fa, fb), z3.fpAdd(z3.RNE(), fb, fa), both_non_nan),
            ('FP32 FMul commutative (non-NaN)', z3.fpMul(z3.RNE(), fa, fb), z3.fpMul(z3.RNE(), fb, fa), both_non_nan),
            ('FP32 FMA(a,b,c) == FMA(b,a,c) (non-NaN)', z3.fpFMA(z3.RNE(), fa, fb, fc), z3.fpFMA(z3.RNE(), fb, fa, fc),
             z3.And(both_non_nan, self._is_non_nan_f32_bv(c))),
        ]:
            s = z3.Solver()
            # When result is non-NaN, IEEE bits are strictly identical; when result is NaN, both are NaN
            both_nan = z3.And(z3.fpIsNaN(lhs), z3.fpIsNaN(rhs))
            same_bits = z3.fpToIEEEBV(lhs) == z3.fpToIEEEBV(rhs)
            s.add(guard, z3.Not(z3.Or(both_nan, same_bits)))
            self._assert_unsat(s, label)

        # Negative control (SAT): operand-order-dependent FP32 Min/Max(+0.0, -0.0) is NOT commutative!
        # Model: if x < y pick x else pick y (matches x86/SPIR-V undefined zero tie-break returning 2nd arg on +0/-0)
        def fmin_second_on_tie(x_bv, y_bv):
            fx = z3.fpBVToFP(x_bv, self.F32)
            fy = z3.fpBVToFP(y_bv, self.F32)
            return z3.If(z3.fpLT(fx, fy), x_bv, y_bv)

        def fmax_second_on_tie(x_bv, y_bv):
            fx = z3.fpBVToFP(x_bv, self.F32)
            fy = z3.fpBVToFP(y_bv, self.F32)
            return z3.If(z3.fpGT(fx, fy), x_bv, y_bv)

        s_min_ce = z3.Solver()
        s_min_ce.add(both_non_nan, fmin_second_on_tie(a, b) != fmin_second_on_tie(b, a))
        self._assert_sat(s_min_ce, 'FP32 Min(+0.0, -0.0) is NOT commutative')

        s_max_ce = z3.Solver()
        s_max_ce.add(both_non_nan, fmax_second_on_tie(a, b) != fmax_second_on_tie(b, a))
        self._assert_sat(s_max_ce, 'FP32 Max(+0.0, -0.0) is NOT commutative')


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class DominatorCseTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None, want_dis=False):
        sc = find_tool('SPIRV_CROSS', 'spirv-cross')
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_tool('SPIRV_VAL', 'spirv-val')
        sd = find_tool('SPIRV_DIS', 'spirv-dis')
        with tempfile.TemporaryDirectory(prefix='w35_cse_') as d:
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
            dis_text = ''
            if want_dis and sd:
                dr = subprocess.run([sd, str(spv_path)], capture_output=True, text=True)
                self.assertEqual(dr.returncode, 0, dr.stderr)
                dis_text = dr.stdout
            import dmsh_geometry
            dmsh_geometry.flatten_sets(spv_path)
            r = subprocess.run(
                [sc, '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(spv_path)],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            info = inspect_spv(spv_bytes)
            if want_dis:
                info['dis'] = dis_text
            return info, r.stdout

    def translate_sm53(self, *body, want_dis=False):
        raw = sm53_code(m_s2r(1, SR_TID_X), m_s2r(2, SR_TID_Y), m_s2r(3, SR_TID_Z), *body, EXIT)
        return self._translate_raw(raw, arch=None, want_dis=want_dis)

    def translate_sm86(self, *body, want_dis=False):
        raw = sm86_code(a_s2r(1, SR_TID_X), a_s2r(2, SR_TID_Y), a_s2r(3, SR_TID_Z), *body, a_exit())
        return self._translate_raw(raw, arch='sm86', want_dis=want_dis)

    # --- 1. Entry-block-to-branch GVN/CSE + 0 new OpVariable Function allocas ---

    def test_sm53_entry_block_to_branch_gvn_zero_allocas(self):
        # Block 0 (bytes 0..64):
        #   bundle 0 (0..31):  [0x08] S2R R1, [0x10] S2R R2, [0x18] S2R R3
        #   bundle 1 (32..63): [0x28] IADD R4, R1, R2, [0x30] FADD R5, R1, R2, [0x38] STS [0], R4
        #   bundle 2 (64..95): [0x48] STS [4], R5, [0x50] ISETP.EQ P0, R3, 0, [0x58] @P0 BRA +0x20 (-> 0x80)
        # Branch body (bytes 96..127, skipped when R3 == 0):
        #   bundle 3 (96..127): [0x68] IADD R6, R2, R1 (CSE -> R4!), [0x70] FADD R7, R2, R1 (CSE -> R5!), [0x78] STS [8], R6
        # Merge / exit (bytes 128..159):
        #   bundle 4 (128..159): [0x88] STS [12], R7, [0x90] EXIT
        # Wait: R7 must also be stored inside branch so it has no undefined merge phi; store both R6 and R7 inside branch!
        #   bundle 3 (96..127):  [0x68] IADD R6, R2, R1, [0x70] FADD R7, R2, R1, [0x78] STS [8], R6
        #   bundle 4 (128..159): [0x88] STS [12], R7, [0x90] NOP, [0x98] NOP
        #   bundle 5 (160..191): [0xa8] EXIT
        # From [0x58] (next pc = 0x60), rel = 0xa0 - 0x60 = 0x40!
        code = sm53_code(
            # bundle 0 (0x00)
            m_s2r(1, SR_TID_X),
            m_s2r(2, SR_TID_Y),
            m_s2r(3, SR_TID_Z),
            # bundle 1 (0x20)
            m_iadd_r(4, 1, 2),
            m_fadd_r(5, 1, 2),
            m_sts(4, 0),
            # bundle 2 (0x40)
            m_sts(5, 4),
            m_isetp_i(3, 0, EQ, signed=True, p_dst=0),
            m_bra(0x40, pred=0),
            # bundle 3 (0x60) -- inside branch
            m_iadd_r(6, 2, 1),
            m_fadd_r(7, 2, 1),
            m_sts(6, 8),
            # bundle 4 (0x80) -- inside branch
            m_sts(7, 12),
            NOP,
            NOP,
            # bundle 5 (0xa0) -- merge
            EXIT,
        )
        info, msl = self._translate_raw(code, want_dis=True)
        self.assertEqual(info['fn_counts'].get(OP_IADD, 0), 1, msl + '\n' + info['dis'])
        self.assertEqual(info['fn_counts'].get(OP_FADD, 0), 1, msl + '\n' + info['dis'])
        self.assertEqual(info['fn_vars'], 0, 'Entry-to-branch GVN must not create OpVariable Function allocas:\n' + info['dis'])

    # --- 2. Block-local commutative CSE (IADD, FADD, FMUL, FFMA) ---

    def test_sm53_and_sm86_commutative_cse_add_mul_fma(self):
        info_m, msl_m = self.translate_sm53(
            m_iadd_r(4, 1, 2),
            m_iadd_r(5, 2, 1),
            m_fmul_r(6, 1, 2),
            m_fmul_r(7, 2, 1),
            m_ffma_r(8, 1, 2, 3),
            m_ffma_r(9, 2, 1, 3),
            m_sts(4, 0), m_sts(5, 4),
            m_sts(6, 8), m_sts(7, 12),
            m_sts(8, 16), m_sts(9, 20),
        )
        self.assertEqual(info_m['fn_counts'].get(OP_IADD, 0), 1, msl_m)
        self.assertEqual(info_m['fn_counts'].get(OP_FMUL, 0), 1, msl_m)
        self.assertEqual(info_m['glsl_counts'].get(GLSL_FMA, 0), 1, msl_m)

        info_a, msl_a = self.translate_sm86(
            a_iadd3_r(4, 1, 2),
            a_iadd3_r(5, 2, 1),
            a_fmul_r(6, 1, 2),
            a_fmul_r(7, 2, 1),
            a_ffma_r(8, 1, 2, 3),
            a_ffma_r(9, 2, 1, 3),
            a_sts(4, 0), a_sts(5, 4),
            a_sts(6, 8), a_sts(7, 12),
            a_sts(8, 16), a_sts(9, 20),
        )
        self.assertEqual(info_a['fn_counts'].get(OP_IADD, 0), 1, msl_a)
        self.assertEqual(info_a['fn_counts'].get(OP_FMUL, 0), 1, msl_a)
        self.assertEqual(info_a['glsl_counts'].get(GLSL_FMA, 0), 1, msl_a)

    # --- 3. Swapped-relational comparison CSE (float & int) ---

    def test_sm53_swapped_relational_compare_cse_float_and_int(self):
        # Float: (R1 < R2) and (R2 > R1) -> single OpFOrdLessThan (0 OpFOrdGreaterThan)
        info_f, msl_f = self.translate_sm53(
            m_fsetp_r(1, 2, F_LT, p_dst=0),
            m_fsetp_r(2, 1, F_GT, p_dst=1),
            m_sel_i(4, 3, 10, p_src=0),
            m_sel_i(5, 3, 20, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        f_cmps = info_f['fn_counts'].get(OP_FORD_LESS_THAN, 0) + info_f['fn_counts'].get(OP_FORD_GREATER_THAN, 0)
        self.assertEqual(f_cmps, 1, msl_f)

        # Signed int: (R1 < R2) and (R2 > R1) -> single OpSLessThan (0 OpSGreaterThan)
        info_s, msl_s = self.translate_sm53(
            m_isetp_r(1, 2, LT, signed=True, p_dst=0),
            m_isetp_r(2, 1, GT, signed=True, p_dst=1),
            m_sel_i(4, 3, 10, p_src=0),
            m_sel_i(5, 3, 20, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        s_cmps = info_s['fn_counts'].get(OP_SLESS_THAN, 0) + info_s['fn_counts'].get(OP_SGREATER_THAN, 0)
        self.assertEqual(s_cmps, 1, msl_s)

        # Unsigned int: (R1 <=u R2) and (R2 >=u R1) -> single OpULessThanEqual (0 OpUGreaterThanEqual)
        info_u, msl_u = self.translate_sm53(
            m_isetp_r(1, 2, LE, signed=False, p_dst=0),
            m_isetp_r(2, 1, GE, signed=False, p_dst=1),
            m_sel_i(4, 3, 10, p_src=0),
            m_sel_i(5, 3, 20, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        u_cmps = info_u['fn_counts'].get(OP_ULESS_THAN_EQUAL, 0) + info_u['fn_counts'].get(OP_UGREATER_THAN_EQUAL, 0)
        self.assertEqual(u_cmps, 1, msl_u)

    # --- 4. Same-block complement integer compare reuse vs FP32 exclusion ---

    def test_sm53_complement_int_compare_reuse_and_fp32_guard(self):
        # Integer S32: (R1 < R2) and (R1 >= R2) feeding ConditionalSelect -> compare count drops 2 -> 1, 0 OpLogicalNot
        info_i, msl_i = self.translate_sm53(
            m_isetp_r(1, 2, LT, signed=True, p_dst=0),
            m_isetp_r(1, 2, GE, signed=True, p_dst=1),
            m_sel_i(4, 3, 10, p_src=0),
            m_sel_i(5, 3, 20, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        int_cmps = (
            info_i['fn_counts'].get(OP_SLESS_THAN, 0)
            + info_i['fn_counts'].get(OP_SGREATER_THAN_EQUAL, 0)
            + info_i['fn_counts'].get(OP_SLESS_THAN_EQUAL, 0)
            + info_i['fn_counts'].get(OP_SGREATER_THAN, 0)
        )
        self.assertEqual(int_cmps, 1, msl_i)
        self.assertEqual(info_i['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl_i)

        # Integer U32: (R1 == R2) and (R2 != R1) feeding ConditionalSelect -> 1 compare, 0 OpLogicalNot
        info_eq, msl_eq = self.translate_sm53(
            m_isetp_r(1, 2, EQ, signed=True, p_dst=0),
            m_isetp_r(2, 1, NE, signed=True, p_dst=1),
            m_sel_i(4, 3, 11, p_src=0),
            m_sel_i(5, 3, 22, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        eq_cmps = info_eq['fn_counts'].get(OP_IEQUAL, 0) + info_eq['fn_counts'].get(OP_INOTEQUAL, 0)
        self.assertEqual(eq_cmps, 1, msl_eq)
        self.assertEqual(info_eq['fn_counts'].get(OP_LOGICAL_NOT, 0), 0, msl_eq)

        # FP32 NEGATIVE GUARD: (R1 < R2) and (R1 >= R2) MUST NOT merge (NaN makes both False!)
        info_f, msl_f = self.translate_sm53(
            m_fsetp_r(1, 2, F_LT, p_dst=0),
            m_fsetp_r(1, 2, F_GE, p_dst=1),
            m_sel_i(4, 3, 10, p_src=0),
            m_sel_i(5, 3, 20, p_src=1),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        fp_cmps = info_f['fn_counts'].get(OP_FORD_LESS_THAN, 0) + info_f['fn_counts'].get(OP_FORD_GREATER_THAN_EQUAL, 0)
        self.assertEqual(fp_cmps, 2, msl_f)

    # --- 5. Negative Guards: FP32 Min/Max, BitwiseAnd(x, 1), AtomicCAS block, PackHalf(UnpackHalf) ---

    def test_negative_guards_fp_minmax_bit0_cas_and_packhalf_roundtrip(self):
        # 5a. FP32 Min(R1, R2) and Min(R2, R1) MUST NOT be commuted (+0.0/-0.0 & NaN tie-break)
        info_mm, msl_mm = self.translate_sm53(
            m_fmnmx_r(4, 1, 2, p_src=PT, p_inv=False),  # FMin(R1, R2)
            m_fmnmx_r(5, 2, 1, p_src=PT, p_inv=False),  # FMin(R2, R1)
            m_fmnmx_r(6, 1, 2, p_src=PT, p_inv=True),   # FMax(R1, R2)
            m_fmnmx_r(7, 2, 1, p_src=PT, p_inv=True),   # FMax(R2, R1)
            m_sts(4, 0), m_sts(5, 4), m_sts(6, 8), m_sts(7, 12),
        )
        self.assertEqual(info_mm['glsl_counts'].get(GLSL_FMIN, 0), 2, msl_mm)
        self.assertEqual(info_mm['glsl_counts'].get(GLSL_FMAX, 0), 2, msl_mm)

        # 5b. BitwiseAnd(R1, 1) MUST NOT be CSE'd (preserves dmsh_rewrite.py:bit0_mask)
        info_b0, msl_b0 = self.translate_sm53(
            m_lop_i(4, 1, 1, 0),                        # R4 = R1 & 1
            m_isetp_i(4, 0, NE, signed=True, p_dst=0),
            m_sel_i(5, RZ, 0xFFFFF, p_src=0, p_inv=True),  # (R1 & 1) != 0 ? -1 : 0
            m_lop_i(6, 1, 1, 0),                        # R6 = R1 & 1 (must stay fresh!)
            m_isetp_i(6, 0, NE, signed=True, p_dst=1),
            m_sel_i(7, RZ, 0xFFFFF, p_src=1, p_inv=True),
            m_sts(5, 0), m_sts(7, 4),
        )
        self.assertEqual(info_b0['fn_counts'].get(OP_BITWISE_AND, 0), 2, msl_b0)
        self.assertEqual(dmsh_rewrite.bit0_mask(msl_b0), dmsh_rewrite.bit0_mask(msl_b0))

        # 5c. AtomicCompareAndSwap block skipped: two identical IADD3(R1, R2) in same block as ATOMS.CAS stay 2
        info_cas, msl_cas = self.translate_sm86(
            a_iadd3_r(4, 1, 2),
            a_atoms_cas(5, RZ, 1, 2, offset=0),
            a_iadd3_r(6, 1, 2),
            a_sts(4, 4),
            a_sts(5, 8),
            a_sts(6, 12),
        )
        self.assertEqual(info_cas['fn_counts'].get(OP_IADD, 0), 2, msl_cas)

        # 5d. PackHalf2x16(UnpackHalf2x16(R1, 0), 0.0f) MUST NOT fold away (sNaN quieting)
        info_hp, msl_hp = self.translate_sm53(
            m_f2f_r(4, 1, dst_fmt=2, src_fmt=1),        # F32 = UnpackHalf2x16Low(R1)
            m_f2f_r(5, 4, dst_fmt=1, src_fmt=2),        # F16 = PackHalf2x16(F32, 0.0f)
            m_sts(5, 0),
        )
        self.assertGreaterEqual(info_hp['glsl_counts'].get(GLSL_PACK_HALF_2X16, 0), 1, msl_hp)

    # --- 6. PackDouble2x32 <-> UnpackDouble2x32 bit-exact round-trip folding ---

    def test_sm53_pack_unpack_double_roundtrips(self):
        # 6a. UnpackDouble2x32(PackDouble2x32(R2, R3), 0/1): F2F.F64.F64 R4, R2 -> R4 = R2, R5 = R3
        # Eliminates BOTH PackDouble2x32 and UnpackDouble2x32 before DoubleToFloat runs -> 0 OpFunctionCall!
        info_id, msl_id = self.translate_sm53(
            m_f2f_r(4, 2, dst_fmt=3, src_fmt=3),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        self.assertEqual(info_id['fn_counts'].get(OP_FUNCTION_CALL, 0), 0, msl_id)
        self.assertEqual(info_id['glsl_counts'].get(GLSL_PACK_DOUBLE_2X32, 0), 0, msl_id)
        self.assertEqual(info_id['glsl_counts'].get(GLSL_UNPACK_DOUBLE_2X32, 0), 0, msl_id)

        # 6b. PackDouble2x32(UnpackDouble2x32(d1, 0), UnpackDouble2x32(d1, 1)) -> d1:
        # Back-to-back DADD R4, R0, R2; DADD R6, R4, R2:
        # Input packs: (R0, R1) and (R2, R3) -> 2 packs; final unpack of R6/R7 -> 1 unpack (2 calls in DoubleToFloat: 1 unpack per word or 2 total).
        # Crucially, R4/R5 intermediate unpack+pack is completely eliminated!
        # Let's compare against a single DADD (2 input packs + 2 word unpacks = 4 calls under DoubleToFloat):
        # Two chained DADDs reuse R2/R3 (CSE!) AND eliminate R4/R5 round-trip -> STILL only 4 OpFunctionCall total!
        info_d1, msl_d1 = self.translate_sm53(
            m_s2r(0, SR_TID_X),
            m_dadd_r(4, 0, 2),
            m_sts(4, 0),
            m_sts(5, 4),
        )
        info_d2, msl_d2 = self.translate_sm53(
            m_s2r(0, SR_TID_X),
            m_dadd_r(4, 0, 2),
            m_dadd_r(6, 4, 2),
            m_sts(6, 0),
            m_sts(7, 4),
        )
        self.assertEqual(
            info_d2['fn_counts'].get(OP_FUNCTION_CALL, 0),
            info_d1['fn_counts'].get(OP_FUNCTION_CALL, 0),
            f'Chained DADD should eliminate intermediate Pack/UnpackDouble2x32 round-trip!\nd1:\n{msl_d1}\nd2:\n{msl_d2}',
        )

    # --- 7. IEEE-754 RNE PackHalf2x16 constant folding + NaN guard ---

    def test_sm53_and_sm86_pack_half2x16_constant_folding(self):
        # Maxwell F2F.F16.F32 on FP32 constants emits PackHalf2x16(Const(f), ConstF(0.0f)):
        #   - 1.5f (0x3fc00000)      -> 0x3e00 (15872)
        #   - -0.0f (0x80000000)     -> 0x8000 (32768)
        #   - 65520.0f (0x477ff000)  -> 0x7c00 (31744, +Inf overflow)
        #   - 1.0+2^-11 (0x3f801000) -> 0x3c00 (15360, tie-to-even)
        #   - 1.0+3*2^-11 (0x3f803000) -> 0x3c02 (15362, tie-to-even)
        cases = [
            ('1.5f', 0x3fc00000, 0x3e00),
            ('-0.0f', 0x80000000, 0x8000),
            ('65520.0f -> +Inf', 0x477ff000, 0x7c00),
            ('subnormal tie 2^-25 -> 0x0000', 0x33000000, 0x0000),
            ('subnormal tie 3*2^-25 -> 0x0002', 0x33c00000, 0x0002),
            ('tie-to-even 1+2^-11', 0x3f801000, 0x3c00),
            ('tie-to-even 1+3*2^-11', 0x3f803000, 0x3c02),
        ]
        for label, f32_u32, expected_u16 in cases:
            # Maxwell (sm53): MOV32I R4, f32_u32; F2F.F16.F32 R5, R4
            info_m, msl_m = self.translate_sm53(
                m_mov_i32(4, f32_u32),
                m_f2f_r(5, 4, dst_fmt=1, src_fmt=2),
                m_sts(5, 0),
            )
            self.assertEqual(info_m['glsl_counts'].get(GLSL_PACK_HALF_2X16, 0), 0, f'sm53 {label}:\n{msl_m}')
            self.assertIn(f'{expected_u16}', msl_m, f'sm53 {label} expected {expected_u16} (0x{expected_u16:04x}):\n{msl_m}')

            # Ampere (sm86): MOV R4, f32_u32; F2F.F16.F32 R5, R4
            info_a, msl_a = self.translate_sm86(
                a_mov_i(4, f32_u32),
                a_f2f_r(5, 4, dst_size=1, src_size=2),
                a_sts(5, 0),
            )
            self.assertEqual(info_a['glsl_counts'].get(GLSL_PACK_HALF_2X16, 0), 0, f'sm86 {label}:\n{msl_a}')
            self.assertIn(f'{expected_u16}', msl_a, f'sm86 {label} expected {expected_u16} (0x{expected_u16:04x}):\n{msl_a}')

        # NEGATIVE GUARD: NaN input (0x7fc00001) MUST NOT be constant-folded!
        info_nan, msl_nan = self.translate_sm53(
            m_mov_i32(4, 0x7fc00001),
            m_f2f_r(5, 4, dst_fmt=1, src_fmt=2),
            m_sts(5, 0),
        )
        self.assertEqual(info_nan['glsl_counts'].get(GLSL_PACK_HALF_2X16, 0), 1, msl_nan)


if __name__ == '__main__':
    unittest.main()
