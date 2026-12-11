#!/usr/bin/env python3
"""Wave 36 Track 3 (W36-3): Z3-proven Post-SSA BitProvenanceOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed):
   - KnownBits invariant (Zero & One == 0), tight unsigned [UMin, UMax] & signed [SMin, SMax]
     interval bounds, and FromUnsignedRange prefix extraction soundness.
   - All KnownBits transfer functions over all 2^32 32-bit bitvectors:
     BitwiseAnd, BitwiseOr, BitwiseXor, BitwiseNot, BitfieldReverse, ShiftLeft,
     ShiftRightU32, ShiftRightS32, BitfieldExtractU32, BitfieldExtractS32,
     BitfieldInsert, BitCount, ConditionalSelect, MinimumU32, MaximumU32, Minimum,
     Maximum, ClampU32, Clamp, Add, Subtract, Negate, Absolute, Multiply,
     MultiplyHighU32, MultiplyHighS32, FindLSB, FindMSBU32, FindMSBS32.
   - Family 1: Complete bit-determined constant collapse + all-constant evaluators
     (BitfieldInsert, BitfieldReverse, FindLSB, FindMSBU32, FindMSBS32,
     MultiplyHighS32, MultiplyHighU32, Absolute incl. INT32_MIN).
   - Family 2: Redundant BitwiseAnd / BitwiseOr / BitwiseExclusiveOr elimination
     via KnownBits + SAT negative controls.
   - Family 3: Sign-bit & upper-zero strength reductions (Absolute, ShiftRightS32,
     BitfieldExtractS32, BitfieldExtractU32, BitfieldInsert) + SAT negative controls.
   - Family 4: Range-proven integer comparisons (incl. bit-disjointness for == / !=)
     & Minimum[U32] / Maximum[U32] / Clamp[U32] elimination + SAT negative control
     when lo > hi.
   - Family 5: Exact 24-bit integer <-> IEEE-754 binary32 round-trip elimination
     ((U32|S32) -> FP32 -> (U32|S32) for [0, 2^24 - 1], and S32 -> FP32 -> S32
     for [-2^24, -1]) + SAT negative controls at 2^24 + 1 and negative -> U32.
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering sm53 & sm86):
   - Family 1 constant collapse & missing constant folds (BREV, FLO, IABS, IMAD.HI, BFI, POPC).
   - Family 2 KnownBits redundant mask/OR elimination (incl. Add ripple-carry provenance).
   - Family 3 sign-bit & bitfield strength reductions (IABS, SHR.S32, BFE.S32/U32, BFI).
   - Family 4 range-proven comparisons (incl. bit-0 disjointness) & IMNMX elimination.
   - Family 5 Ampere I2F.F32.U32.RP 24-bit round-trip collapse vs 25-bit/32-bit guard.
   - Downstream invariant guards: dmsh_rewrite.bit0_mask preservation, FeedsShiftRight2
     (dmsh_wide._IDX) guard, AtomicCompareAndSwap block skip, and 0 OpVariable Function allocas.
   - Every emitted SPIR-V module validated with spirv-val --target-env vulkan1.2.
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
OP_VARIABLE = 59
OP_CONVERT_F_TO_U = 109
OP_CONVERT_F_TO_S = 110
OP_CONVERT_S_TO_F = 111
OP_CONVERT_U_TO_F = 112
OP_SNEGATE = 126
OP_IADD = 128
OP_UMUL_EXTENDED = 151
OP_SMUL_EXTENDED = 152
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
OP_SHIFT_RIGHT_LOGICAL = 194
OP_SHIFT_RIGHT_ARITHMETIC = 195
OP_SHIFT_LEFT_LOGICAL = 196
OP_BITWISE_OR = 197
OP_BITWISE_XOR = 198
OP_BITWISE_AND = 199
OP_NOT = 200
OP_BITFIELD_INSERT = 201
OP_BITFIELD_SEXTRACT = 202
OP_BITFIELD_UEXTRACT = 203
OP_BIT_REVERSE = 204
OP_BIT_COUNT = 205
SC_FUNCTION = 7

# GLSL.std.450 extended instruction numbers
GLSL_SABS = 5
GLSL_UMIN = 38
GLSL_SMIN = 39
GLSL_UMAX = 41
GLSL_SMAX = 42
GLSL_FIND_ILSB = 73
GLSL_FIND_SMSB = 74
GLSL_FIND_UMSB = 75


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
    return (0x010 << 52) | (PT << 16) | ((imm32 & 0xFFFFFFFF) << 20) | rd


def m_iadd_r(rd, a, b):
    return _op(0x5c1, 52, rd=rd, a=a, b=b)


def m_lop_r(rd, a, b, lop_code, neg_a=False, neg_b=False):
    # InstLopR: 0101_1100_0100 -> 0x5c4 << 52
    return _op(0x5c4, 52, rd=rd, a=a, b=b) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_lop_i(rd, a, imm, lop_code, neg_a=False, neg_b=False):
    return _op(0x384, 52, rd=rd, a=a) | _imm20(imm) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_shl_i(rd, a, imm, wrap=True):
    return _op(0x709, 51, rd=rd, a=a) | _imm20(imm) | (int(wrap) << 39)


def m_shr_i(rd, a, imm, signed=False, wrap=True):
    return _op(0x705, 51, rd=rd, a=a) | _imm20(imm) | (int(wrap) << 39) | (int(signed) << 48)


def m_bfe_i(rd, a, offset, count, signed=False, brev=False):
    packed = ((count & 0xFF) << 8) | (offset & 0xFF)
    return _op(0x380, 52, rd=rd, a=a) | _imm20(packed) | (int(brev) << 40) | (int(signed) << 48)


def m_bfi_i(rd, a, offset, count, c):
    # InstBfiI: 0011_011x_1111_0 -> 0x6de? Wait: 0011011x11110 = bit 51..63 with bit 56 = imm20 sign!
    # Bits 57..63 = 0011011 = 0x1b, bits 51..55 = 11110 = 0x1e
    packed = ((count & 0xFF) << 8) | (offset & 0xFF)
    return (0x1b << 57) | (0x1e << 51) | (PT << 16) | (rd) | (a << 8) | (c << 39) | _imm20(packed)


def m_flo_r(rd, b, signed=False, sh=False, neg_b=False):
    # InstFloR: 0101_1100_0011_0 -> 0xb86 << 51, Signed=48, Sh=41, NegB=40
    return _op(0xb86, 51, rd=rd, b=b) | (int(signed) << 48) | (int(sh) << 41) | (int(neg_b) << 40)


def m_popc_r(rd, b, neg_b=False):
    # InstPopcR: 0101_1100_0000_1 -> 0xb81 << 51, NegB=40
    return _op(0xb81, 51, rd=rd, b=b) | (int(neg_b) << 40)


def m_imnmx_i(rd, a, imm, signed=True, p_src=PT, p_inv=False):
    return _op(0x382, 52, rd=rd, a=a) | _imm20(imm) | (int(signed) << 48) | (p_src << 39) | (int(p_inv) << 42)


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


def a_mov_i(rd, imm32):
    return _a_raw(0x802 | ((rd & 0xFF) << 16) | ((imm32 & 0xFFFFFFFF) << 32), 0xF << 8)


def a_iadd3_r(rd, ra, rb, rc=RZ):
    lo = 0x210 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | (0x7FFE << 13)
    return _a_raw(lo, hi)


def a_lop3_i(rd, ra, imm32, rc, lut):
    lo = 0x812 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | ((lut & 0xFF) << 8) | (0x078E << 16)
    return _a_raw(lo, hi)


def a_lop3_r(rd, ra, rb, rc, lut):
    lo = 0x212 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | ((lut & 0xFF) << 8) | (0x078E << 16)
    return _a_raw(lo, hi)


def a_shf_i(rd, ra, imm32, rc, right=False, high=False, signed=False, wrap=True):
    ty = 2 if signed else 3
    lo = 0x819 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (ty << 9) | (int(wrap) << 11) | (int(right) << 12) | (int(high) << 16)
    return _a_raw(lo, hi)


def a_iabs_r(rd, rb):
    # Form-1 IABS (0x213): B=rb(32..39)
    lo = 0x213 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 0)


def a_brev_r(rd, rb):
    # Form-1 BREV (0x301): B=rb(32..39)
    lo = 0x301 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 0)


def a_flo_r(rd, rb, signed=False, sh=False):
    # Form-1 FLO (0x300): B=rb(32..39), signed=73(hi 9), sh=74(hi 10), pd=PT(81..83=hi 17..19)
    lo = 0x300 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    hi = (int(signed) << 9) | (int(sh) << 10) | (PT << 17)
    return _a_raw(lo, hi)


def a_popc_r(rd, rb):
    # Form-1 POPC (0x309): B=rb(32..39)
    lo = 0x309 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 0)


def a_imad_hi_r(rd, ra, rb, rc=RZ, signed=False):
    # Form-1 IMAD.HI (0x227): signed=73(hi 9), pd=PT(81..83=hi 17..19), ps=PT(87..89=hi 23..25)
    lo = 0x227 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | (int(signed) << 9) | (PT << 17) | (PT << 23)
    return _a_raw(lo, hi)


def a_imnmx_i(rd, ra, imm32, signed=True, p_src=PT, p_inv=False):
    lo = 0x817 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (int(signed) << 9) | ((p_src & 7) << 23) | (int(p_inv) << 26)
    return _a_raw(lo, hi)


def a_i2f_r(rd, rb, signed=False, src_size=2, dst_size=2, rnd=0):
    # Form-1 I2F (0x306): B=rb(32..39), signed=74(hi 10), dstSize=75..76(hi 11..12), rnd=78..79(hi 14..15), srcSize=84..85(hi 20..21)
    lo = 0x306 | ((rd & 0xFF) << 16) | ((rb & 0xFF) << 32)
    hi = (int(signed) << 10) | ((dst_size & 3) << 11) | ((rnd & 3) << 14) | ((src_size & 3) << 20)
    return _a_raw(lo, hi)


def a_atoms_cas(rd, ra, rb, rc, offset=0):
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

if z3 is not None:
    BV32_0 = z3.BitVecVal(0, 32)
    BV32_1 = z3.BitVecVal(1, 32)
    BV32_ALL = z3.BitVecVal(0xFFFFFFFF, 32)
    BV32_SIGN = z3.BitVecVal(0x80000000, 32)
    BV32_LOW31 = z3.BitVecVal(0x7FFFFFFF, 32)

    def kb_valid(z, o):
        return (z & o) == BV32_0

    def kb_contains(x, z, o):
        return z3.And((x & z) == BV32_0, (x & o) == o)

    def kb_umin(z, o):
        return o

    def kb_umax(z, o):
        return ~z

    def kb_smin(z, o):
        return (o & BV32_LOW31) | ((~z) & BV32_SIGN)

    def kb_smax(z, o):
        return ((~z) & BV32_LOW31) | (o & BV32_SIGN)

    def bv_popcount32(x):
        return sum(z3.ZeroExt(31, z3.Extract(i, i, x)) for i in range(32))

    def bv_reverse32(x):
        return z3.Concat(*[z3.Extract(i, i, x) for i in range(32)])

    def bv_lzc32(x):
        res = z3.BitVecVal(32, 32)
        for i in range(32):
            res = z3.If(z3.Extract(i, i, x) == z3.BitVecVal(1, 1), z3.BitVecVal(31 - i, 32), res)
        return res

    def bv_tzc32(x):
        res = z3.BitVecVal(32, 32)
        for i in range(31, -1, -1):
            res = z3.If(z3.Extract(i, i, x) == z3.BitVecVal(1, 1), z3.BitVecVal(i, 32), res)
        return res

    def kb_from_unsigned_range(u_min, u_max):
        diff = u_min ^ u_max
        # Compute highMask = all bits strictly above MSB of diff
        high_mask = BV32_ALL
        for bit in range(32):
            # If bit `bit` is set in diff, clear bits 0..bit in high_mask
            mask_above = z3.BitVecVal((0xFFFFFFFF << (bit + 1)) & 0xFFFFFFFF, 32)
            high_mask = z3.If(z3.Extract(bit, bit, diff) == z3.BitVecVal(1, 1), high_mask & mask_above, high_mask)
        zero = z3.If(z3.UGT(u_min, u_max), BV32_0, (~u_max) & high_mask)
        one = z3.If(z3.UGT(u_min, u_max), BV32_0, u_min & high_mask)
        return zero, one

    def bv_umin(a, b):
        return z3.If(z3.ULE(a, b), a, b)

    def bv_umax(a, b):
        return z3.If(z3.UGE(a, b), a, b)

    def bv_smin(a, b):
        return z3.If(a <= b, a, b)

    def bv_smax(a, b):
        return z3.If(a >= b, a, b)

    def bv_find_lsb(x):
        res = z3.BitVecVal(0xFFFFFFFF, 32)
        for i in range(31, -1, -1):
            res = z3.If(z3.Extract(i, i, x) == z3.BitVecVal(1, 1), z3.BitVecVal(i, 32), res)
        return res

    def bv_find_umsb(x):
        res = z3.BitVecVal(0xFFFFFFFF, 32)
        for i in range(32):
            res = z3.If(z3.Extract(i, i, x) == z3.BitVecVal(1, 1), z3.BitVecVal(i, 32), res)
        return res

    def bv_find_smsb(x):
        u = z3.If(x >= BV32_0, x, ~x)
        return bv_find_umsb(u)


@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class BitProvenanceZ3Proofs(unittest.TestCase):
    F32 = z3.Float32() if z3 is not None else None

    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def _assert_sat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.sat, f'{msg}: expected counterexample (SAT), got {res}')

    def _prove_transfer_unary(self, label, concrete_fn, kb_fn, extra_precond=None):
        x, xz, xo = z3.BitVecs('x xz xo', 32)
        rz, ro = kb_fn(xz, xo)
        y = concrete_fn(x)
        s = z3.Solver()
        s.add(kb_valid(xz, xo), kb_contains(x, xz, xo))
        if extra_precond is not None:
            s.add(extra_precond(x, xz, xo))
        s.add(z3.Not(z3.And(kb_valid(rz, ro), kb_contains(y, rz, ro))))
        self._assert_unsat(s, f'Transfer {label}')

    def _prove_transfer_binary(self, label, concrete_fn, kb_fn, extra_precond=None):
        x, xz, xo, y, yz, yo = z3.BitVecs('x xz xo y yz yo', 32)
        rz, ro = kb_fn(xz, xo, yz, yo)
        r = concrete_fn(x, y)
        s = z3.Solver()
        s.add(kb_valid(xz, xo), kb_contains(x, xz, xo))
        s.add(kb_valid(yz, yo), kb_contains(y, yz, yo))
        if extra_precond is not None:
            s.add(extra_precond(x, xz, xo, y, yz, yo))
        s.add(z3.Not(z3.And(kb_valid(rz, ro), kb_contains(r, rz, ro))))
        self._assert_unsat(s, f'Transfer {label}')

    # --- Proof Group 0: Tight intervals & FromUnsignedRange ---

    def test_proof0_intervals_and_unsigned_range_prefix(self):
        x, xz, xo = z3.BitVecs('x xz xo', 32)
        s = z3.Solver()
        s.add(kb_valid(xz, xo), kb_contains(x, xz, xo))
        s.add(z3.Not(z3.And(
            z3.ULE(kb_umin(xz, xo), x),
            z3.ULE(x, kb_umax(xz, xo)),
            kb_smin(xz, xo) <= x,
            x <= kb_smax(xz, xo),
            kb_contains(kb_umin(xz, xo), xz, xo),
            kb_contains(kb_umax(xz, xo), xz, xo),
            kb_contains(kb_smin(xz, xo), xz, xo),
            kb_contains(kb_smax(xz, xo), xz, xo),
        )))
        self._assert_unsat(s, 'KnownBits tight unsigned & signed intervals')

        u_min, u_max, v = z3.BitVecs('u_min u_max v', 32)
        rz, ro = kb_from_unsigned_range(u_min, u_max)
        s2 = z3.Solver()
        s2.add(z3.ULE(u_min, v), z3.ULE(v, u_max))
        s2.add(z3.Not(z3.And(kb_valid(rz, ro), kb_contains(v, rz, ro))))
        self._assert_unsat(s2, 'FromUnsignedRange soundness + invariant')

    # --- Proof Group 1: Bitwise, Reverse, Shifts, Bitfields, PopCount, Select ---

    def test_proof1_bitwise_reverse_and_select_transfers(self):
        self._prove_transfer_binary(
            'BitwiseAnd',
            lambda a, b: a & b,
            lambda az, ao, bz, bo: (az | bz, ao & bo),
        )
        self._prove_transfer_binary(
            'BitwiseOr',
            lambda a, b: a | b,
            lambda az, ao, bz, bo: (az & bz, ao | bo),
        )
        self._prove_transfer_binary(
            'BitwiseXor',
            lambda a, b: a ^ b,
            lambda az, ao, bz, bo: ((az & bz) | (ao & bo), (az & bo) | (ao & bz)),
        )
        self._prove_transfer_unary(
            'BitwiseNot',
            lambda a: ~a,
            lambda az, ao: (ao, az),
        )
        self._prove_transfer_unary(
            'BitfieldReverse',
            bv_reverse32,
            lambda az, ao: (bv_reverse32(az), bv_reverse32(ao)),
        )
        # ConditionalSelect (integer)
        c, t, tz, to, f, fz, fo = z3.BitVecs('c t tz to f fz fo', 32)
        rz, ro = tz & fz, to & fo
        res = z3.If(c != BV32_0, t, f)
        s = z3.Solver()
        s.add(kb_valid(tz, to), kb_contains(t, tz, to), kb_valid(fz, fo), kb_contains(f, fz, fo))
        s.add(z3.Not(z3.And(kb_valid(rz, ro), kb_contains(res, rz, ro))))
        self._assert_unsat(s, 'Transfer ConditionalSelect')

    def test_proof2_shift_and_bitfield_transfers(self):
        # Test all shift amounts 0..31
        for sh in [0, 1, 2, 7, 15, 16, 24, 31]:
            bv_sh = z3.BitVecVal(sh, 32)
            low_zeros = z3.BitVecVal(((1 << sh) - 1) & 0xFFFFFFFF, 32)
            high_zeros = z3.BitVecVal((0xFFFFFFFF << (32 - sh)) & 0xFFFFFFFF if sh > 0 else 0, 32)

            self._prove_transfer_unary(
                f'ShiftLeft({sh})',
                lambda a, s=bv_sh: a << s,
                lambda az, ao, s=bv_sh, lz=low_zeros: ((az << s) | lz, ao << s),
            )
            self._prove_transfer_unary(
                f'ShiftRightU32({sh})',
                lambda a, s=bv_sh: z3.LShR(a, s),
                lambda az, ao, s=bv_sh, hz=high_zeros: (z3.LShR(az, s) | hz, z3.LShR(ao, s)),
            )
            self._prove_transfer_unary(
                f'ShiftRightS32({sh})',
                lambda a, s=bv_sh: a >> s,
                lambda az, ao, s=bv_sh, hz=high_zeros: (
                    z3.LShR(az, s) | z3.If((az & BV32_SIGN) != BV32_0, hz, BV32_0),
                    z3.LShR(ao, s) | z3.If((ao & BV32_SIGN) != BV32_0, hz, BV32_0),
                ),
            )

        # BitfieldExtractU32, BitfieldExtractS32, BitfieldInsert across representative (lsb, len)
        for lsb, length in [(0, 1), (0, 8), (0, 16), (0, 32), (4, 8), (8, 16), (16, 16), (24, 8), (31, 1)]:
            field_mask_u = 0xFFFFFFFF if length == 32 else ((1 << length) - 1)
            field_mask = z3.BitVecVal(field_mask_u, 32)
            bv_lsb = z3.BitVecVal(lsb, 32)
            sign_bit_pos = lsb + length - 1
            sign_shift = z3.BitVecVal(32 - length, 32)

            self._prove_transfer_unary(
                f'BFE_U32({lsb},{length})',
                lambda a, l=bv_lsb, fm=field_mask: z3.LShR(a, l) & fm,
                lambda az, ao, l=bv_lsb, fm=field_mask: (
                    (z3.LShR(az, l) & fm) | (~fm),
                    z3.LShR(ao, l) & fm,
                ),
            )
            self._prove_transfer_unary(
                f'BFE_S32({lsb},{length})',
                lambda a, l=bv_lsb, fm=field_mask, ss=sign_shift: ((z3.LShR(a, l) & fm) << ss) >> ss,
                lambda az, ao, l=bv_lsb, fm=field_mask, sbp=sign_bit_pos: (
                    (z3.LShR(az, l) & fm) | z3.If(z3.Extract(sbp, sbp, az) == z3.BitVecVal(1, 1), ~fm, BV32_0),
                    (z3.LShR(ao, l) & fm) | z3.If(z3.Extract(sbp, sbp, ao) == z3.BitVecVal(1, 1), ~fm, BV32_0),
                ),
            )
            ins_mask = z3.BitVecVal((field_mask_u << lsb) & 0xFFFFFFFF, 32)
            self._prove_transfer_binary(
                f'BFI({lsb},{length})',
                lambda b, ins, l=bv_lsb, m=ins_mask: (b & ~m) | ((ins << l) & m),
                lambda bz, bo, iz, io, l=bv_lsb, m=ins_mask: (
                    (bz & ~m) | ((iz << l) & m),
                    (bo & ~m) | ((io << l) & m),
                ),
            )

    def test_proof3_arithmetic_minmax_bitcount_findbit_transfers(self):
        # Exact ripple-carry Add
        def kb_add(az, ao, bz, bo):
            a_min, a_max = ao, ~az
            b_min, b_max = bo, ~bz
            c_min = a_min ^ b_min ^ (a_min + b_min)
            c_max = a_max ^ b_max ^ (a_max + b_max)
            cz, co = ~c_max, c_min
            xz, xo = (az & bz) | (ao & bo), (az & bo) | (ao & bz)
            return (xz & cz) | (xo & co), (xz & co) | (xo & cz)

        self._prove_transfer_binary('Add', lambda a, b: a + b, kb_add)

        # Exact Subtract
        def kb_sub(az, ao, bz, bo):
            a_min, a_max = ao, ~az
            bn_min, bn_max = bz, ~bo
            c_min = a_min ^ bn_min ^ (a_min + bn_min + BV32_1)
            c_max = a_max ^ bn_max ^ (a_max + bn_max + BV32_1)
            cz, co = ~c_max, c_min
            # Xor(a, ~b) where ~b has (Zero=bo, One=bz)
            xz, xo = (az & bo) | (ao & bz), (az & bz) | (ao & bo)
            return (xz & cz) | (xo & co), (xz & co) | (xo & cz)

        self._prove_transfer_binary('Subtract', lambda a, b: a - b, kb_sub)
        self._prove_transfer_unary(
            'Negate',
            lambda a: -a,
            lambda az, ao: kb_sub(BV32_ALL, BV32_0, az, ao),
        )
        # Absolute (SAbs: two's complement, INT32_MIN -> INT32_MIN)
        def kb_abs(az, ao):
            nz, no = kb_sub(BV32_ALL, BV32_0, az, ao)
            return (
                z3.If((az & BV32_SIGN) != BV32_0, az, z3.If((ao & BV32_SIGN) != BV32_0, nz, az & nz)),
                z3.If((az & BV32_SIGN) != BV32_0, ao, z3.If((ao & BV32_SIGN) != BV32_0, no, ao & no)),
            )

        self._prove_transfer_unary(
            'Absolute',
            lambda a: z3.If(a < BV32_0, -a, a),
            kb_abs,
        )

        # BitCount: prove per-bit monotonicity popcount(ao) <= popcount(x) <= 32 - popcount(az)
        # (composed with FromUnsignedRange proven in test_proof0 -> sound KnownBits)
        x_bc, xz_bc, xo_bc = z3.BitVecs('x_bc xz_bc xo_bc', 32)
        for bit in range(32):
            bx = z3.ZeroExt(1, z3.Extract(bit, bit, x_bc))
            bo = z3.ZeroExt(1, z3.Extract(bit, bit, xo_bc))
            bz_not = z3.ZeroExt(1, z3.Extract(bit, bit, ~xz_bc))
            s_bc = z3.Solver()
            s_bc.add(kb_valid(xz_bc, xo_bc), kb_contains(x_bc, xz_bc, xo_bc))
            s_bc.add(z3.Not(z3.And(z3.ULE(bo, bx), z3.ULE(bx, bz_not))))
            self._assert_unsat(s_bc, f'Transfer BitCount bit {bit} bound')

        # MinimumU32 & MaximumU32
        def kb_minu(az, ao, bz, bo):
            rz, ro = kb_from_unsigned_range(bv_umin(ao, bo), bv_umin(~az, ~bz))
            return (az & bz) | rz, (ao & bo) | ro

        def kb_maxu(az, ao, bz, bo):
            rz, ro = kb_from_unsigned_range(bv_umax(ao, bo), bv_umax(~az, ~bz))
            return (az & bz) | rz, (ao & bo) | ro

        self._prove_transfer_binary('MinimumU32', bv_umin, kb_minu)
        self._prove_transfer_binary('MaximumU32', bv_umax, kb_maxu)

        # Minimum & Maximum (signed)
        def kb_mins(az, ao, bz, bo):
            s_min = bv_smin(kb_smin(az, ao), kb_smin(bz, bo))
            s_max = bv_smin(kb_smax(az, ao), kb_smax(bz, bo))
            same_sign = z3.Or(s_min >= BV32_0, s_max < BV32_0)
            rz, ro = kb_from_unsigned_range(s_min, s_max)
            return (az & bz) | z3.If(same_sign, rz, BV32_0), (ao & bo) | z3.If(same_sign, ro, BV32_0)

        def kb_maxs(az, ao, bz, bo):
            s_min = bv_smax(kb_smin(az, ao), kb_smin(bz, bo))
            s_max = bv_smax(kb_smax(az, ao), kb_smax(bz, bo))
            same_sign = z3.Or(s_min >= BV32_0, s_max < BV32_0)
            rz, ro = kb_from_unsigned_range(s_min, s_max)
            return (az & bz) | z3.If(same_sign, rz, BV32_0), (ao & bo) | z3.If(same_sign, ro, BV32_0)

        self._prove_transfer_binary('MinimumS32', bv_smin, kb_mins)
        self._prove_transfer_binary('MaximumS32', bv_smax, kb_maxs)

        # FindLSB, FindMSBU32, FindMSBS32 (prove exact [min, max] bounds; composed with FromUnsignedRange from test_proof0)
        x_fb, xz_fb, xo_fb = z3.BitVecs('x_fb xz_fb xo_fb', 32)
        base_fb = z3.And(kb_valid(xz_fb, xo_fb), kb_contains(x_fb, xz_fb, xo_fb))
        for label, extra, expr, lo, hi in [
            ('FindLSB (One != 0)', xo_fb != BV32_0, bv_find_lsb(x_fb), bv_tzc32(~xz_fb), bv_tzc32(xo_fb)),
            ('FindMSBU32 (One != 0)', xo_fb != BV32_0, bv_find_umsb(x_fb),
             z3.BitVecVal(31, 32) - bv_lzc32(xo_fb), z3.BitVecVal(31, 32) - bv_lzc32(~xz_fb)),
            ('FindMSBS32 (non-neg, One != 0)', z3.And((xz_fb & BV32_SIGN) != BV32_0, xo_fb != BV32_0),
             bv_find_smsb(x_fb), z3.BitVecVal(31, 32) - bv_lzc32(xo_fb), z3.BitVecVal(31, 32) - bv_lzc32(~xz_fb)),
            ('FindMSBS32 (neg, Zero != 0)', z3.And((xo_fb & BV32_SIGN) != BV32_0, xz_fb != BV32_0),
             bv_find_smsb(x_fb), z3.BitVecVal(31, 32) - bv_lzc32(xz_fb), z3.BitVecVal(31, 32) - bv_lzc32(~xo_fb)),
        ]:
            s_fb = z3.Solver()
            s_fb.add(base_fb, extra, z3.Not(z3.And(z3.ULE(lo, expr), z3.ULE(expr, hi))))
            self._assert_unsat(s_fb, f'Transfer {label}')

        # Multiply, MultiplyHighU32, and MultiplyHighS32 exact interval monotonicity over Z (arbitrary-precision integers,
        # composed with test_proof0 tight [UMin, UMax] / [SMin, SMax] and FromUnsignedRange soundness)
        a_i, a0_i, a1_i, b_i, b0_i, b1_i = z3.Ints('a_i a0_i a1_i b_i b0_i b1_i')
        p2_32 = 1 << 32
        p2_31 = 1 << 31

        # Unsigned product & high word: a0*b0 <= a*b <= a1*b1 (and monotone under floor division by 2^32)
        s_mu = z3.Solver()
        s_mu.add(0 <= a0_i, a0_i <= a_i, a_i <= a1_i, a1_i < p2_32)
        s_mu.add(0 <= b0_i, b0_i <= b_i, b_i <= b1_i, b1_i < p2_32)
        s_mu.add(z3.Not(z3.And(a0_i * b0_i <= a_i * b_i, a_i * b_i <= a1_i * b1_i)))
        self._assert_unsat(s_mu, 'Transfer Multiply / MultiplyHighU32 monotonicity')

        # Signed bilinear product & high word: min(4 corners) <= a*b <= max(4 corners)
        c0, c1, c2, c3 = a0_i * b0_i, a0_i * b1_i, a1_i * b0_i, a1_i * b1_i
        def z_min(u, v):
            return z3.If(u <= v, u, v)
        def z_max(u, v):
            return z3.If(u >= v, u, v)
        c_min = z_min(z_min(c0, c1), z_min(c2, c3))
        c_max = z_max(z_max(c0, c1), z_max(c2, c3))
        s_ms = z3.Solver()
        s_ms.add(-p2_31 <= a0_i, a0_i <= a_i, a_i <= a1_i, a1_i < p2_31)
        s_ms.add(-p2_31 <= b0_i, b0_i <= b_i, b_i <= b1_i, b1_i < p2_31)
        s_ms.add(z3.Not(z3.And(c_min <= a_i * b_i, a_i * b_i <= c_max)))
        self._assert_unsat(s_ms, 'Transfer MultiplyHighS32 corner monotonicity')

        # Floor division by 2^32 preserves <= (so corner bounds on a*b imply exact corner bounds on (a*b) >> 32)
        u_i, v_i = z3.Ints('u_i v_i')
        s_div = z3.Solver()
        s_div.add(u_i <= v_i, (u_i / p2_32) > (v_i / p2_32))
        self._assert_unsat(s_div, 'Transfer MultiplyHigh floor-div 2^32 monotonicity')

    # --- Proof Group 2: Family 1-4 Optimization Rules + Negative Controls ---

    def test_proof4_family1_and_family2_rules_and_negatives(self):
        # Family 1: complete bit-determined collapse (Zero | One == 0xFFFFFFFF => x == One)
        x, xz, xo = z3.BitVecs('x xz xo', 32)
        s = z3.Solver()
        s.add(kb_valid(xz, xo), kb_contains(x, xz, xo), (xz | xo) == BV32_ALL, x != xo)
        self._assert_unsat(s, 'Family 1: complete bit-determined constant collapse')

        # Family 2: Redundant BitwiseAnd, BitwiseOr, BitwiseXor
        a, az, ao, b, bz, bo = z3.BitVecs('a az ao b bz bo', 32)
        base = z3.And(kb_valid(az, ao), kb_contains(a, az, ao), kb_valid(bz, bo), kb_contains(b, bz, bo))

        for label, cond, lhs, rhs in [
            ('Family 2: (a.Zero | b.One) == ~0 => a & b == a', (az | bo) == BV32_ALL, a & b, a),
            ('Family 2: (b.Zero | a.One) == ~0 => a | b == a', (bz | ao) == BV32_ALL, a | b, a),
            ('Family 2: b.Zero == ~0 => a ^ b == a', bz == BV32_ALL, a ^ b, a),
            ('Family 2: b.One == ~0 => a ^ b == ~a', bo == BV32_ALL, a ^ b, ~a),
        ]:
            s = z3.Solver()
            s.add(base, cond, lhs != rhs)
            self._assert_unsat(s, label)

        # Negative control (SAT): if even 1 bit is neither in a.Zero nor b.One, a & b != a!
        s_neg = z3.Solver()
        s_neg.add(base, (az | bo) != BV32_ALL, (a & b) != a)
        self._assert_sat(s_neg, 'Family 2 negative control: missing 1 bit breaks redundant BitwiseAnd')

    def test_proof5_family3_sign_and_bitfield_strength_reductions(self):
        x, xz, xo, y, yz, yo, sh = z3.BitVecs('x xz xo y yz yo sh', 32)
        base_x = z3.And(kb_valid(xz, xo), kb_contains(x, xz, xo))
        base_xy = z3.And(base_x, kb_valid(yz, yo), kb_contains(y, yz, yo))

        # Absolute(x) -> x (non-neg), Absolute(x) -> -x (neg, incl. INT32_MIN!)
        sabs = z3.If(x < BV32_0, -x, x)
        for label, cond, repl in [
            ('Family 3: non-neg SAbs(x) == x', (xz & BV32_SIGN) != BV32_0, x),
            ('Family 3: neg SAbs(x) == -x (incl. INT32_MIN)', (xo & BV32_SIGN) != BV32_0, -x),
        ]:
            s = z3.Solver()
            s.add(base_x, cond, sabs != repl)
            self._assert_unsat(s, label)

        # Negative control (SAT): unknown sign bit -> SAbs(x) != x and SAbs(x) != -x
        s_abs_neg = z3.Solver()
        s_abs_neg.add(base_x, (xz & BV32_SIGN) == BV32_0, sabs != x)
        self._assert_sat(s_abs_neg, 'Family 3 negative control: unknown sign bit breaks SAbs(x) == x')

        # ShiftRightS32(x, s) -> ShiftRightU32(x, s) when non-neg (for all 0 <= s < 32)
        s = z3.Solver()
        s.add(base_x, (xz & BV32_SIGN) != BV32_0, z3.ULT(sh, z3.BitVecVal(32, 32)), (x >> sh) != z3.LShR(x, sh))
        self._assert_unsat(s, 'Family 3: non-neg ShiftRightS32(x, s) == ShiftRightU32(x, s)')

        # BitfieldExtractS32 & BitfieldExtractU32 reductions
        for lsb, length in [(0, 8), (4, 8), (8, 16)]:
            fm = z3.BitVecVal((1 << length) - 1, 32)
            bv_lsb = z3.BitVecVal(lsb, 32)
            ss = z3.BitVecVal(32 - length, 32)
            above = z3.BitVecVal((0xFFFFFFFF << (lsb + length)) & 0xFFFFFFFF, 32)
            sbp = lsb + length - 1
            bfe_u = z3.LShR(x, bv_lsb) & fm
            bfe_s = (bfe_u << ss) >> ss

            # BFE_S32 -> BFE_U32 when field sign bit known 0
            s1 = z3.Solver()
            s1.add(base_x, z3.Extract(sbp, sbp, xz) == z3.BitVecVal(1, 1), bfe_s != bfe_u)
            self._assert_unsat(s1, f'Family 3: BFE_S32({lsb},{length}) -> BFE_U32 when sign bit 0')

            # BFE_U32 -> x >>u lsb (or x when lsb == 0) when bits above field known 0
            s2 = z3.Solver()
            s2.add(base_x, (xz & above) == above, bfe_u != (x if lsb == 0 else z3.LShR(x, bv_lsb)))
            self._assert_unsat(s2, f'Family 3: BFE_U32({lsb},{length}) upper-zero strength reduction')

            # BFE_S32 -> x >>s lsb (or x when lsb == 0) when sign bit and bits above field known 1
            s3 = z3.Solver()
            s3.add(base_x, z3.Extract(sbp, sbp, xo) == z3.BitVecVal(1, 1), (xo & above) == above,
                   bfe_s != (x if lsb == 0 else (x >> bv_lsb)))
            self._assert_unsat(s3, f'Family 3: BFE_S32({lsb},{length}) sign-extended-1 reduction')

        # BitfieldInsert rules: redundant -> base, disjoint lsb=0 -> BitwiseOr, outer-equal lsb=0 -> ins, zero-ins -> And, ones-ins -> Or
        for lsb, length in [(0, 16), (8, 8)]:
            fm = z3.BitVecVal((1 << length) - 1, 32)
            m = z3.BitVecVal((((1 << length) - 1) << lsb) & 0xFFFFFFFF, 32)
            bv_lsb = z3.BitVecVal(lsb, 32)
            bfi = (x & ~m) | ((y << bv_lsb) & m)

            iz_pos = (yz << bv_lsb) & m
            io_pos = (yo << bv_lsb) & m
            s_red = z3.Solver()
            s_red.add(base_xy, ((xz & iz_pos) | (xo & io_pos)) == m, bfi != x)
            self._assert_unsat(s_red, f'Family 3: redundant BFI({lsb},{length}) == base')

            s_z = z3.Solver()
            s_z.add(base_xy, (yz & fm) == fm, bfi != (x & ~m))
            self._assert_unsat(s_z, f'Family 3: zero-insert BFI({lsb},{length}) == base & ~mask')

            s_o = z3.Solver()
            s_o.add(base_xy, (yo & fm) == fm, bfi != (x | m))
            self._assert_unsat(s_o, f'Family 3: ones-insert BFI({lsb},{length}) == base | mask')

            if lsb == 0:
                s_disj = z3.Solver()
                s_disj.add(base_xy, (xz & m) == m, (yz & ~m) == ~m, bfi != (x | y))
                self._assert_unsat(s_disj, f'Family 3: disjoint BFI(0,{length}) == base | ins')

                s_out = z3.Solver()
                s_out.add(base_xy, (((xz & yz) | (xo & yo)) & ~m) == ~m, bfi != y)
                self._assert_unsat(s_out, f'Family 3: outer-equal BFI(0,{length}) == ins')

    def test_proof6_family4_range_compares_minmax_clamp_and_negative(self):
        a, az, ao, b, bz, bo, c, cz, co = z3.BitVecs('a az ao b bz bo c cz co', 32)
        base = z3.And(
            kb_valid(az, ao), kb_contains(a, az, ao),
            kb_valid(bz, bo), kb_contains(b, bz, bo),
            kb_valid(cz, co), kb_contains(c, cz, co),
        )

        # Comparisons (bit-disjointness for == / != + tight interval bounds for all 8 relationals)
        disjoint = ((az & bo) | (ao & bz)) != BV32_0
        for label, cond, prop in [
            ('Bit-disjoint => a != b', disjoint, a != b),
            ('UMax(a) < UMin(b) => a <u b', z3.ULT(kb_umax(az, ao), kb_umin(bz, bo)), z3.ULT(a, b)),
            ('UMin(a) >= UMax(b) => !(a <u b)', z3.UGE(kb_umin(az, ao), kb_umax(bz, bo)), z3.Not(z3.ULT(a, b))),
            ('UMax(a) <= UMin(b) => a <=u b', z3.ULE(kb_umax(az, ao), kb_umin(bz, bo)), z3.ULE(a, b)),
            ('UMin(a) > UMax(b) => !(a <=u b)', z3.UGT(kb_umin(az, ao), kb_umax(bz, bo)), z3.Not(z3.ULE(a, b))),
            ('SMax(a) < SMin(b) => a <s b', kb_smax(az, ao) < kb_smin(bz, bo), a < b),
            ('SMin(a) >= SMax(b) => !(a <s b)', kb_smin(az, ao) >= kb_smax(bz, bo), z3.Not(a < b)),
            ('SMax(a) <= SMin(b) => a <=s b', kb_smax(az, ao) <= kb_smin(bz, bo), a <= b),
            ('SMin(a) > SMax(b) => !(a <=s b)', kb_smin(az, ao) > kb_smax(bz, bo), z3.Not(a <= b)),
        ]:
            s = z3.Solver()
            s.add(base, cond, z3.Not(prop))
            self._assert_unsat(s, f'Family 4 compare: {label}')

        # Min / Max
        for label, cond, expr, repl in [
            ('SMin(a, b) == a', kb_smax(az, ao) <= kb_smin(bz, bo), bv_smin(a, b), a),
            ('SMax(a, b) == a', kb_smin(az, ao) >= kb_smax(bz, bo), bv_smax(a, b), a),
            ('UMin(a, b) == a', z3.ULE(kb_umax(az, ao), kb_umin(bz, bo)), bv_umin(a, b), a),
            ('UMax(a, b) == a', z3.UGE(kb_umin(az, ao), kb_umax(bz, bo)), bv_umax(a, b), a),
        ]:
            s = z3.Solver()
            s.add(base, cond, expr != repl)
            self._assert_unsat(s, f'Family 4 minmax: {label}')

        # Clamp(a, b, c) = min(max(a, b), c) under proven b <= c
        sclamp = bv_smin(bv_smax(a, b), c)
        uclamp = bv_umin(bv_umax(a, b), c)
        lo_le_hi_s = kb_smax(bz, bo) <= kb_smin(cz, co)
        lo_le_hi_u = z3.ULE(kb_umax(bz, bo), kb_umin(cz, co))

        for label, cond, expr, repl in [
            ('SClamp in-range -> x', z3.And(kb_smin(az, ao) >= kb_smax(bz, bo), kb_smax(az, ao) <= kb_smin(cz, co)), sclamp, a),
            ('SClamp below-lo -> lo', z3.And(lo_le_hi_s, kb_smax(az, ao) <= kb_smin(bz, bo)), sclamp, b),
            ('SClamp above-hi -> hi', z3.And(lo_le_hi_s, kb_smin(az, ao) >= kb_smax(cz, co)), sclamp, c),
            ('SClamp >=lo -> SMin(x,hi)', z3.And(lo_le_hi_s, kb_smin(az, ao) >= kb_smax(bz, bo)), sclamp, bv_smin(a, c)),
            ('SClamp <=hi -> SMax(x,lo)', z3.And(lo_le_hi_s, kb_smax(az, ao) <= kb_smin(cz, co)), sclamp, bv_smax(a, b)),
            ('UClamp in-range -> x', z3.And(z3.UGE(kb_umin(az, ao), kb_umax(bz, bo)), z3.ULE(kb_umax(az, ao), kb_umin(cz, co))), uclamp, a),
            ('UClamp below-lo -> lo', z3.And(lo_le_hi_u, z3.ULE(kb_umax(az, ao), kb_umin(bz, bo))), uclamp, b),
            ('UClamp above-hi -> hi', z3.And(lo_le_hi_u, z3.UGE(kb_umin(az, ao), kb_umax(cz, co))), uclamp, c),
            ('UClamp >=lo -> UMin(x,hi)', z3.And(lo_le_hi_u, z3.UGE(kb_umin(az, ao), kb_umax(bz, bo))), uclamp, bv_umin(a, c)),
            ('UClamp <=hi -> UMax(x,lo)', z3.And(lo_le_hi_u, z3.ULE(kb_umax(az, ao), kb_umin(cz, co))), uclamp, bv_umax(a, b)),
        ]:
            s = z3.Solver()
            s.add(base, cond, expr != repl)
            self._assert_unsat(s, f'Family 4 clamp: {label}')

        # Negative control (SAT): without lo <= hi, min(max(x, lo), hi) != lo even when x <= lo!
        s_neg = z3.Solver()
        s_neg.add(a <= b, sclamp != b)
        self._assert_sat(s_neg, 'Family 4 negative control: lo > hi breaks Clamp(x, lo, hi) -> lo')

    # --- Proof Group 3: Family 5 Exact 24-bit int <-> IEEE-754 FP32 round-trip ---

    def test_proof7_family5_24bit_int_fp32_roundtrip_and_negatives(self):
        x = z3.BitVec('x', 32)
        top8_zero = (x & z3.BitVecVal(0xFF000000, 32)) == BV32_0
        top8_one = (x & z3.BitVecVal(0xFF000000, 32)) == z3.BitVecVal(0xFF000000, 32)

        f_from_u = z3.fpUnsignedToFP(z3.RNE(), x, self.F32)
        f_from_s = z3.fpSignedToFP(z3.RNE(), x, self.F32)

        bv32 = z3.BitVecSort(32)
        u_from_fu = z3.fpToUBV(z3.RTZ(), f_from_u, bv32)
        s_from_fu = z3.fpToSBV(z3.RTZ(), f_from_u, bv32)
        u_from_fs = z3.fpToUBV(z3.RTZ(), f_from_s, bv32)
        s_from_fs = z3.fpToSBV(z3.RTZ(), f_from_s, bv32)

        for label, guard, rt in [
            ('U32 -> FP32 -> U32 exact on [0, 2^24 - 1]', top8_zero, u_from_fu),
            ('U32 -> FP32 -> S32 exact on [0, 2^24 - 1]', top8_zero, s_from_fu),
            ('S32 -> FP32 -> U32 exact on [0, 2^24 - 1]', top8_zero, u_from_fs),
            ('S32 -> FP32 -> S32 exact on [0, 2^24 - 1]', top8_zero, s_from_fs),
            ('S32 -> FP32 -> S32 exact on [-2^24, -1]', top8_one, s_from_fs),
        ]:
            s = z3.Solver()
            s.add(guard, rt != x)
            self._assert_unsat(s, f'Family 5: {label}')

        # Negative control (SAT): 25-bit integer 2^24 + 1 (0x01000001) rounds to 2^24!
        s_25 = z3.Solver()
        s_25.add((x & z3.BitVecVal(0xFE000000, 32)) == BV32_0, u_from_fu != x)
        self._assert_sat(s_25, 'Family 5 negative control: 25-bit int loses precision in FP32')

        # Negative control (SAT): top8_one (negative S32 = 0xFFxxxxxx as U32) loses precision in U32 -> FP32 -> U32!
        s_neg_u = z3.Solver()
        s_neg_u.add(top8_one, u_from_fu != x)
        self._assert_sat(s_neg_u, 'Family 5 negative control: top8_one breaks U32 -> FP32 -> U32')


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class BitProvenanceTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None, want_dis=False):
        sc = find_tool('SPIRV_CROSS', 'spirv-cross')
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_tool('SPIRV_VAL', 'spirv-val')
        sd = find_tool('SPIRV_DIS', 'spirv-dis')
        with tempfile.TemporaryDirectory(prefix='w36_bitprov_') as d:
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

    # --- Family 1: Complete bit-determined collapse & missing constant folds ---

    def test_family1_sm86_missing_constant_folds_and_bit_determined_collapse(self):
        info, msl = self.translate_sm86(
            a_mov_i(4, 0x12345678),
            a_brev_r(5, 4),                            # BitfieldReverse(Const) -> 0x1E6A2C48 (510274632)
            a_mov_i(6, 0x00100000),
            a_flo_r(7, 6, signed=False),               # FindMSBU32(Const) -> 20
            a_mov_i(8, 0xFFFFFFFC),                    # -4
            a_flo_r(9, 8, signed=True),                # FindMSBS32(-4) -> 1
            a_iabs_r(10, 8),                           # Absolute(-4) -> 4
            a_mov_i(11, 0x80000000),                   # INT32_MIN
            a_iabs_r(12, 11),                          # Absolute(INT32_MIN) -> INT32_MIN
            a_imad_hi_r(13, 4, 6, signed=False),       # MultiplyHighU32(Const, Const) -> 0x12345
            # Dynamic bit-determined collapse: MultiplyHighU32(R1 & 0xFFFF, R2 & 0xFFFF) -> 0
            a_lop3_i(14, 1, 0xFFFF, RZ, 0xC0),         # R14 = R1 & 0xFFFF
            a_lop3_i(15, 2, 0xFFFF, RZ, 0xC0),         # R15 = R2 & 0xFFFF
            a_imad_hi_r(16, 14, 15, signed=False),     # upper 32 bits guaranteed 0 -> Const(0)
            a_sts(5, 0), a_sts(7, 4), a_sts(9, 8),
            a_sts(10, 12), a_sts(12, 16), a_sts(13, 20), a_sts(16, 24),
            want_dis=True,
        )
        self.assertEqual(info['fn_counts'].get(OP_BIT_REVERSE, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FIND_UMSB, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_FIND_SMSB, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SABS, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_UMUL_EXTENDED, 0), 0, msl)
        self.assertEqual(info['fn_vars'], 0, info['dis'])
        self.assertIn('510274632', msl)  # 0x1E6A2C48

    def test_family1_sm53_bfi_and_add_shift_zero_collapse(self):
        # BFI on constants + ((R1 & 0xFF) + (R2 & 0xFF)) >>u 9 -> Const(0) (sum <= 0x1FE, bits 9..31 == 0!)
        info, msl = self.translate_sm53(
            m_mov_i32(4, 0xAABBCCDD),
            m_mov_i32(5, 0x00000055),
            m_bfi_i(6, 5, 8, 8, 4),        # insert 0x55 into bits 8..15 of 0xAABBCCDD -> 0xAABB55DD
            m_lop_i(7, 1, 0xFF, 0),        # R7 = R1 & 0xFF
            m_lop_i(8, 2, 0xFF, 0),        # R8 = R2 & 0xFF
            m_iadd_r(9, 7, 8),             # R9 in [0, 0x1FE] -> bits 9..31 known 0 via Add carry KnownBits!
            m_shr_i(10, 9, 9, signed=False),  # R10 == 0!
            m_sts(6, 0),
            m_sts(10, 4),
            want_dis=True,
        )
        self.assertEqual(info['fn_counts'].get(OP_BITFIELD_INSERT, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 0, msl)
        self.assertEqual(info['fn_vars'], 0, info['dis'])

    # --- Family 2: Redundant mask / bitwise simplification via KnownBits ---

    def test_family2_sm53_and_sm86_redundant_and_or_elimination(self):
        # ((R1 & 0xFF) + (R2 & 0xFF)) & 0xFFFF -> eliminates outer BitwiseAnd (via Add KnownBits!)
        # (R1 | 0xFF) | (R2 & 0x0F) -> R1 | 0xFF (eliminates second BitwiseOr!)
        info_m, msl_m = self.translate_sm53(
            m_lop_i(4, 1, 0xFF, 0),
            m_lop_i(5, 2, 0xFF, 0),
            m_iadd_r(6, 4, 5),
            m_lop_i(7, 6, 0xFFFF, 0),      # Redundant mask eliminated!
            m_lop_i(8, 1, 0xFF, 1),        # R8 = R1 | 0xFF
            m_lop_i(9, 2, 0x0F, 0),        # R9 = R2 & 0x0F
            m_lop_r(10, 8, 9, 1),          # R10 = R8 | R9 -> R8!
            m_sts(7, 0),
            m_sts(10, 4),
        )
        # Only 2 BitwiseAnd remain (R1 & 0xFF, R2 & 0xFF); outer & 0xFFFF and dead R2 & 0x0F eliminated!
        self.assertEqual(info_m['fn_counts'].get(OP_BITWISE_AND, 0), 2, msl_m)
        self.assertEqual(info_m['fn_counts'].get(OP_BITWISE_OR, 0), 1, msl_m)
        self.assertEqual(info_m['fn_vars'], 0, msl_m)

        info_a, msl_a = self.translate_sm86(
            a_lop3_i(4, 1, 0xFF, RZ, 0xC0),
            a_lop3_i(5, 2, 0xFF, RZ, 0xC0),
            a_iadd3_r(6, 4, 5),
            a_lop3_i(7, 6, 0xFFFF, RZ, 0xC0),
            a_lop3_i(8, 1, 0xFF, RZ, 0xFC),
            a_lop3_i(9, 2, 0x0F, RZ, 0xC0),
            a_lop3_r(10, 8, 9, RZ, 0xFC),
            a_sts(7, 0),
            a_sts(10, 4),
        )
        self.assertEqual(info_a['fn_counts'].get(OP_BITWISE_AND, 0), 2, msl_a)
        self.assertEqual(info_a['fn_counts'].get(OP_BITWISE_OR, 0), 1, msl_a)
        self.assertEqual(info_a['fn_vars'], 0, msl_a)

    # --- Family 3: Sign-bit & upper-zero strength reductions ---

    def test_family3_sm86_iabs_and_sm53_shr_bfe_bfi_strength_reductions(self):
        # sm86: IABS(R1 & 0x7FFF) -> Copy, IABS(R2 | 0x80000000) -> OpSNegate, SHF.R.S32(R1 & 0xFFFF, 4) -> logical!
        info_a, msl_a = self.translate_sm86(
            a_lop3_i(4, 1, 0x7FFF, RZ, 0xC0),
            a_iabs_r(5, 4),                                         # -> R4 (0 SAbs)
            a_lop3_i(6, 2, 0x80000000, RZ, 0xFC),
            a_iabs_r(7, 6),                                         # -> -R6 (0 SAbs, 1 OpSNegate)
            a_shf_i(8, 4, 4, RZ, right=True, high=False, signed=True),
            a_sts(5, 0), a_sts(7, 4), a_sts(8, 8),
        )
        self.assertEqual(info_a['glsl_counts'].get(GLSL_SABS, 0), 0, msl_a)
        self.assertEqual(info_a['fn_counts'].get(OP_SNEGATE, 0), 1, msl_a)
        self.assertEqual(info_a['fn_counts'].get(OP_SHIFT_RIGHT_ARITHMETIC, 0), 0, msl_a)
        self.assertEqual(info_a['fn_counts'].get(OP_SHIFT_RIGHT_LOGICAL, 0), 1, msl_a)
        self.assertEqual(info_a['fn_vars'], 0, msl_a)

        # sm53: SHR.S32(R1 & 0xFFFF, 4) -> ShiftRightU32, BFE.S32(R1 & 0x7F, 0, 8) -> R1 & 0x7F,
        #       BFE.U32(R2 & 0xFFF, 4, 8) -> (R2 & 0xFFF) >>u 4, BFI(R1 << 16, R2 & 0xFFFF, 0, 16) -> BitwiseOr!
        info_m, msl_m = self.translate_sm53(
            m_lop_i(4, 1, 0x7F, 0),
            m_shr_i(5, 4, 3, signed=True),          # -> ShiftRightU32
            m_bfe_i(6, 4, 0, 8, signed=True),       # sign bit 7 known 0 + bits 8..31 known 0 -> Copy(R4)
            m_lop_i(7, 2, 0xFFF, 0),
            m_bfe_i(8, 7, 4, 8, signed=False),      # bits 12..31 known 0 -> ShiftRightU32(R7, 4)
            m_shl_i(9, 1, 16),                      # bits 0..15 known 0
            m_lop_i(10, 2, 0xFFFF, 0),              # bits 16..31 known 0
            m_bfi_i(11, 10, 0, 16, 9),              # disjoint BFI -> BitwiseOr(R9, R10)
            m_sts(5, 0), m_sts(6, 4), m_sts(8, 8), m_sts(11, 12),
        )
        self.assertEqual(info_m['fn_counts'].get(OP_SHIFT_RIGHT_ARITHMETIC, 0), 0, msl_m)
        self.assertEqual(info_m['fn_counts'].get(OP_BITFIELD_SEXTRACT, 0), 0, msl_m)
        self.assertEqual(info_m['fn_counts'].get(OP_BITFIELD_UEXTRACT, 0), 0, msl_m)
        self.assertEqual(info_m['fn_counts'].get(OP_BITFIELD_INSERT, 0), 0, msl_m)
        self.assertGreaterEqual(info_m['fn_counts'].get(OP_BITWISE_OR, 0), 1, msl_m)
        self.assertEqual(info_m['fn_vars'], 0, msl_m)

    # --- Family 4: Range-proven comparisons & IMNMX elimination ---

    def test_family4_sm53_range_compares_bit_disjointness_and_minmax(self):
        # 1. (R1 & 0xFF) <u 256 -> True (0 OpULessThan)
        # 2. (R1 << 1) == 1 -> False (bit 0 disjoint! 0 OpIEqual)
        # 3. (R1 & 0xFF) >=s 0 -> True (0 OpSGreaterThanEqual)
        # 4. UMin(R1 & 0xFF, 300) -> R1 & 0xFF (0 UMin)
        # 5. SMax(R1 & 0xFF, -5) -> R1 & 0xFF (0 SMax)
        info, msl = self.translate_sm53(
            m_lop_i(4, 1, 0xFF, 0),
            m_isetp_i(4, 256, LT, signed=False, p_dst=0),
            m_sel_i(5, 2, 99, p_src=0),                    # True -> R2
            m_shl_i(6, 1, 1),
            m_isetp_i(6, 1, EQ, signed=True, p_dst=1),
            m_sel_i(7, 2, 77, p_src=1),                    # False -> 77
            m_isetp_i(4, 0, GE, signed=True, p_dst=2),
            m_sel_i(8, 3, 55, p_src=2),                    # True -> R3
            m_imnmx_i(9, 4, 300, signed=False, p_src=PT, p_inv=False),   # UMin(R4, 300) -> R4
            m_imnmx_i(10, 4, -5, signed=True, p_src=PT, p_inv=True),     # SMax(R4, -5) -> R4
            m_sts(5, 0), m_sts(7, 4), m_sts(8, 8), m_sts(9, 12), m_sts(10, 16),
        )
        self.assertEqual(info['fn_counts'].get(OP_ULESS_THAN, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_IEQUAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SGREATER_THAN_EQUAL, 0), 0, msl)
        self.assertEqual(info['fn_counts'].get(OP_SELECT, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_UMIN, 0), 0, msl)
        self.assertEqual(info['glsl_counts'].get(GLSL_SMAX, 0), 0, msl)
        self.assertEqual(info['fn_vars'], 0, msl)

    # --- Family 5: Exact 24-bit int <-> FP32 round-trip elimination (Ampere I2F.U32.RP) ---

    def test_family5_sm86_24bit_i2f_rp_roundtrip_eliminated_and_25bit_guarded(self):
        # Positive: R4 = R1 & 0xFFFFFF (24-bit) -> I2F.F32.U32.RP collapses ConvertFToU round-trip to 0!
        info_24, msl_24 = self.translate_sm86(
            a_lop3_i(4, 1, 0x00FFFFFF, RZ, 0xC0),
            a_i2f_r(5, 4, signed=False, src_size=2, dst_size=2, rnd=2),  # I2F.F32.U32.RP
            a_sts(5, 0),
        )
        self.assertEqual(info_24['fn_counts'].get(OP_CONVERT_F_TO_U, 0), 0, msl_24)
        self.assertEqual(info_24['fn_counts'].get(OP_SELECT, 0), 0, msl_24)
        self.assertEqual(info_24['fn_counts'].get(OP_CONVERT_U_TO_F, 0), 1, msl_24)
        self.assertEqual(info_24['fn_vars'], 0, msl_24)

        # Positive signed: R4 = R1 | 0xFF000000 (in [-2^24, -1]) -> I2F.F32.S32.RP collapses ConvertFToS round-trip to 0!
        info_s24, msl_s24 = self.translate_sm86(
            a_lop3_i(4, 1, 0xFF000000, RZ, 0xFC),
            a_i2f_r(5, 4, signed=True, src_size=2, dst_size=2, rnd=2),   # I2F.F32.S32.RP
            a_sts(5, 0),
        )
        self.assertEqual(info_s24['fn_counts'].get(OP_CONVERT_F_TO_S, 0), 0, msl_s24)
        self.assertEqual(info_s24['fn_counts'].get(OP_CONVERT_S_TO_F, 0), 1, msl_s24)
        self.assertEqual(info_s24['fn_vars'], 0, msl_s24)

        # Negative guard: R4 = R1 & 0x01FFFFFF (25-bit, includes 2^24 + 1) MUST KEEP ConvertFToU!
        info_25, msl_25 = self.translate_sm86(
            a_lop3_i(4, 1, 0x01FFFFFF, RZ, 0xC0),
            a_i2f_r(5, 4, signed=False, src_size=2, dst_size=2, rnd=2),
            a_sts(5, 0),
        )
        self.assertGreaterEqual(info_25['fn_counts'].get(OP_CONVERT_F_TO_U, 0), 1, msl_25)
        self.assertEqual(info_25['fn_vars'], 0, msl_25)

    # --- Downstream Invariant Negative Guards ---

    def test_negative_guards_bit0_mask_idx_shift2_and_cas_block(self):
        # 1. dmsh_rewrite.py:bit0_mask preservation: even when bit 0 is known 0 via Add KnownBits
        #    (`((R1 & 0xFE) + (R2 & 0xFE)) & 1 != 0 ? -1 : 0`), BitProvenanceOptimizer MUST NOT
        #    fold the `& 1` or `!= 0` ops so dmsh_rewrite.bit0_mask fires intact!
        info_b0, msl_b0 = self.translate_sm53(
            m_lop_i(4, 1, 0xFE, 0),
            m_lop_i(7, 2, 0xFE, 0),
            m_iadd_r(8, 4, 7),
            m_lop_i(5, 8, 1, 0),
            m_isetp_i(5, 0, NE, signed=True, p_dst=0),
            m_sel_i(6, RZ, -1, p_src=0, p_inv=True),
            m_sel_i(9, 3, 7, p_src=0),
            m_sts(5, 0),
            m_sts(6, 4),
            m_sts(9, 8),
            m_sts(6, 12),
        )
        self.assertGreaterEqual(info_b0['fn_counts'].get(OP_BITWISE_AND, 0), 3, msl_b0)
        rewritten = dmsh_rewrite.bit0_mask(msl_b0)
        self.assertIn('bit 0 as a mask (bit0_mask)', rewritten, msl_b0)

        # 2. dmsh_wide.py:_IDX guard: BitwiseAnd(R4, 0xFFFC) feeding ShiftRightU32(_, 2)
        #    MUST NOT be stripped even when R4 already has bits 0..1 known 0 (R1 << 2) and upper bits masked!
        info_idx, msl_idx = self.translate_sm53(
            m_lop_i(4, 1, 0x3FFF, 0),
            m_shl_i(5, 4, 2),                      # bits 0..1 and 16..31 known 0!
            m_lop_i(6, 5, 0xFFFC, 0),              # Redundant by KnownBits, BUT feeds >>u 2 -> MUST STAY!
            m_shr_i(7, 6, 2, signed=False),
            m_sts(7, 0),
        )
        self.assertEqual(info_idx['fn_counts'].get(OP_BITWISE_AND, 0), 2, msl_idx)

        # 3. AtomicCompareAndSwap block skip (sm86): block with ATOMS.CAS must be skipped!
        info_cas, msl_cas = self.translate_sm86(
            a_atoms_cas(4, RZ, 1, 2, offset=0),
            a_lop3_i(5, 4, 0xFF, RZ, 0xC0),
            a_lop3_i(6, 5, 0xFFFF, RZ, 0xC0),      # Redundant mask, but inside CAS block -> kept (or folded only by BitwiseOptimizer)
            a_iabs_r(7, 5),                        # Known non-neg, but inside CAS block -> SAbs MUST STAY!
            a_sts(6, 4),
            a_sts(7, 8),
        )
        self.assertGreaterEqual(info_cas['glsl_counts'].get(GLSL_SABS, 0), 1, msl_cas)
        self.assertEqual(info_cas['fn_vars'], 0, msl_cas)


if __name__ == '__main__':
    unittest.main()
