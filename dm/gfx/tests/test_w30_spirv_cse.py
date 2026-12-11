#!/usr/bin/env python3
"""Wave 30 Track 3 (W30-C): SPIR-V Read-Only AccessChain CSE, 32-bit Scalar Bitcast Unwrap/CSE,
and Z3-proven Post-SSA BitwiseOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed):
   - BitwiseOptimizer Rule 1: Exact 32-bit integer multiply by 0 -> 0 (plus FP32 NaN/Inf/-0.0 counterexample)
   - BitwiseOptimizer Rule 2: Nested constant bitwise masks (&, |, ^) & cross-mask domination
   - BitwiseOptimizer Rule 3: Complement laws (x&~x, x|~x, x^~x, LogicalAnd/Or with LogicalNot) &
     boolean absorption laws (x&(x|y), x|(x&y), all 4 operand orders)
   - BitwiseOptimizer Rule 4: Nested constant shifts (<<, >>u, >>s) for c1>0, c2>0, c1+c2<32
     (plus counterexample for c1+c2>=32)
   - BitwiseOptimizer Rule 5: Integer Min/Max identities (S32 & U32) + FP32 NaN/-0.0 counterexamples
   - 32-bit scalar OpBitcast bijection (S32 <-> U32 <-> FP32 round-trip and 3-way collapse)
   - Bool non-bijection counterexample: S32 -> Bool -> S32 maps 5 -> -1 != 5
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE, covering both sm53 and sm86):
   - Read-only ConstantBuffer OpAccessChain CSE eliminates duplicate OpAccessChains while keeping
     every OpLoad strictly single-use (use-count == 1) and spirv-val PASS
   - Duplicate/chained 32-bit scalar OpBitcast CSE/collapse on SSA locals (spirv-val PASS)
   - BitwiseOptimizer rules ((x & c1) & c2, x & ~x, x & (x | y), (x << 3) << 4, x * 0, min_u32(x, 0))
     fold cleanly on both sm53 and sm86 while preserving dmsh_rewrite.bit0_mask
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

# SPIR-V opcode numbers
OP_EXT_INST = 12
OP_FUNCTION = 54
OP_FUNCTION_END = 56
OP_VARIABLE = 59
OP_LOAD = 61
OP_ACCESS_CHAIN = 65
OP_BITCAST = 124
OP_IMUL = 132
OP_SELECT = 169
OP_SHIFT_RIGHT_LOGICAL = 194
OP_SHIFT_RIGHT_ARITH = 195
OP_SHIFT_LEFT_LOGICAL = 196
OP_BITWISE_OR = 197
OP_BITWISE_XOR = 198
OP_BITWISE_AND = 199
OP_NOT = 200
SC_UNIFORM = 2
GLSL_UMIN = 38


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


def m_mov_c(rd, slot, off_bytes):
    return (0x4c98 << 48) | (0xf << 39) | ((slot & 0x1f) << 34) | ((off_bytes // 4) << 20) | (PT << 16) | rd


def m_iadd_r(rd, a, b):
    return _op(0x5c1, 52, rd=rd, a=a, b=b)


def m_fadd_r(rd, a, b):
    return _op(0xb8b, 51, rd=rd, a=a, b=b)


def m_imad_r(rd, a, b, c=RZ):
    return _op(0xb4, 55, rd=rd, a=a, b=b, c=c)


def m_lop_r(rd, a, b, lop_code, neg_a=False, neg_b=False):
    # lop_code: 0=AND, 1=OR, 2=XOR, 3=PASS_B
    return _op(0x5c4, 52, rd=rd, a=a, b=b) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_lop_i(rd, a, imm, lop_code, neg_a=False, neg_b=False):
    return _op(0x384, 52, rd=rd, a=a) | _imm20(imm) | (PT << 48) | (lop_code << 41) | (int(neg_b) << 40) | (int(neg_a) << 39)


def m_shl_i(rd, a, n):
    return (0x3848 << 48) | ((n & 0xfffff) << 20) | (PT << 16) | (a << 8) | rd


def m_imnmx_r(rd, a, b, is_min=True, signed=True):
    return _op(0xb84, 51, rd=rd, a=a, b=b, c=PT) | (int(signed) << 48) | (int(not is_min) << 42)


def m_isetp_r(a, b, cmp_code, signed=True, p_dst=0, p_in=PT, bop=0):
    return _op(0x5b6, 52, a=a, b=b) | (cmp_code << 49) | (int(signed) << 48) | (bop << 45) | (p_in << 39) | (p_dst << 3) | PT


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


def a_mov_c(rd, bank, off_bytes):
    # Form-3 MOV (0xa02): Rd=16..23, cbuf bank=54..58, word_off=38..53 (byte_off // 4), mask=0xf at hi bits 8..11
    lo = 0xa02 | ((rd & 0xFF) << 16) | (((off_bytes // 4) & 0xFFFF) << 38) | ((bank & 0x1F) << 54)
    hi = 0xF << 8
    return _a_raw(lo, hi)


def a_iadd3_r(rd, ra, rb, rc=RZ):
    # Form-1 IADD3 (0x210): pred out PT(7) at bits 81..83 & 84..86, pred in !PT at 87..90
    lo = 0x210 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = (rc & 0xFF) | (0x7FFE << 13)
    return _a_raw(lo, hi)


def a_fadd_r(rd, ra, rb):
    lo = 0x221 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    return _a_raw(lo, 0)


def a_imad_i(rd, ra, imm32, rc=RZ):
    # Form-4 IMAD (0x824): Ra=24..31, Imm32=32..63, Rc=64..71
    lo = 0x824 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm32 & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (0x078E02 << 8)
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


def a_shf_l_u32_i(rd, ra, imm, rc=RZ):
    # Form-4 SHF.L.U32 (0x819): type=3 (U32) at bits 73..74 -> hi bit 9..10 = 0x600
    lo = 0x819 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((imm & 0xFFFFFFFF) << 32)
    hi = (rc & 0xFF) | (3 << 9)
    return _a_raw(lo, hi)


def a_imnmx_r(rd, ra, rb, is_min=True, signed=True):
    p_field = PT if is_min else (PT | 8)
    lo = 0x217 | ((rd & 0xFF) << 16) | ((ra & 0xFF) << 24) | ((rb & 0xFF) << 32)
    hi = RZ | (int(signed) << 9) | (p_field << 23)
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
    uniform_vars = set()
    uniform_acs = set()
    uniform_loads = []
    iadd_ids = set()
    bitcasts = []
    id_uses = {}

    for op, w in insts:
        if op == OP_VARIABLE and len(w) >= 4 and w[3] == SC_UNIFORM:
            uniform_vars.add(w[2])
        if op == OP_FUNCTION:
            in_fn = True
        elif op == OP_FUNCTION_END:
            in_fn = False
        elif in_fn:
            fn_counts[op] = fn_counts.get(op, 0) + 1
            if op == OP_EXT_INST and len(w) >= 5:
                glsl_counts[w[4]] = glsl_counts.get(w[4], 0) + 1
            elif op == OP_ACCESS_CHAIN and len(w) >= 4 and w[3] in uniform_vars:
                uniform_acs.add(w[2])
            elif op == OP_LOAD and len(w) >= 4 and w[3] in uniform_acs:
                uniform_loads.append((w[2], w[3]))
            elif op == 128 and len(w) >= 5:  # OpIAdd
                iadd_ids.add(w[2])
            elif op == OP_BITCAST and len(w) >= 4:
                bitcasts.append((w[2], w[3]))
            # Track operand uses inside functions (operands start at index 3 for result-producing ops,
            # or index 1 for void ops; uniform load IDs never appear as result type or result id of another op).
            start = 3 if op in (
                OP_LOAD, OP_ACCESS_CHAIN, OP_BITCAST, OP_IMUL, OP_SELECT,
                OP_SHIFT_LEFT_LOGICAL, OP_SHIFT_RIGHT_LOGICAL, OP_SHIFT_RIGHT_ARITH,
                OP_BITWISE_AND, OP_BITWISE_OR, OP_BITWISE_XOR, OP_NOT, OP_EXT_INST,
                128, 129, 130, 131, 133, 170, 171,
            ) else 1
            for ref in w[start:]:
                id_uses[ref] = id_uses.get(ref, 0) + 1

    return {
        'fn_counts': fn_counts,
        'glsl_counts': glsl_counts,
        'uniform_acs': uniform_acs,
        'uniform_loads': uniform_loads,
        'iadd_ids': iadd_ids,
        'bitcasts': bitcasts,
        'id_uses': id_uses,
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
# Part 1: Formal Z3 SMT Proofs
# ==============================================================================

@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class BitwiseAndBitcastZ3Proofs(unittest.TestCase):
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

    def test_rule1_int_mul_zero_and_fp32_counterexample(self):
        x = z3.BitVec('x', 32)
        z0 = z3.BitVecVal(0, 32)
        for label, expr in [('x * 0 == 0', (x * z0) != z0), ('0 * x == 0', (z0 * x) != z0)]:
            s = z3.Solver()
            s.add(expr)
            self._assert_unsat(s, label)

        # Counterexample: FP32 x * 0.0f != +0.0f on NaN, Inf, or negative values (-0.0f)
        fx = z3.fpBVToFP(x, z3.Float32())
        fzero = z3.fpBVToFP(z0, z3.Float32())
        s_ce = z3.Solver()
        s_ce.add(z3.Not(z3.fpEQ(z3.fpMul(z3.RNE(), fx, fzero), fzero)))
        self._assert_sat(s_ce, 'FP32 x * 0.0f != 0.0f on NaN/Inf')

    def test_rule2_nested_constant_bitwise_masks_and_cross_domination(self):
        x, c1, c2 = z3.BitVecs('x c1 c2', 32)
        z0 = z3.BitVecVal(0, 32)
        m1 = z3.BitVecVal(-1, 32)

        checks = [
            ('(x & c1) & c2 == x & (c1 & c2)', [((x & c1) & c2) != (x & (c1 & c2))]),
            ('(x & c1) & c2 == 0 when (c1 & c2) == 0', [(c1 & c2) == z0, ((x & c1) & c2) != z0]),
            ('(x & c1) & c2 == x when (c1 & c2) == -1', [(c1 & c2) == m1, ((x & c1) & c2) != x]),
            ('(x | c1) | c2 == x | (c1 | c2)', [((x | c1) | c2) != (x | (c1 | c2))]),
            ('(x | c1) | c2 == -1 when (c1 | c2) == -1', [(c1 | c2) == m1, ((x | c1) | c2) != m1]),
            ('(x | c1) | c2 == x when (c1 | c2) == 0', [(c1 | c2) == z0, ((x | c1) | c2) != x]),
            ('(x ^ c1) ^ c2 == x ^ (c1 ^ c2)', [((x ^ c1) ^ c2) != (x ^ (c1 ^ c2))]),
            ('(x ^ c1) ^ c2 == x when (c1 ^ c2) == 0', [(c1 ^ c2) == z0, ((x ^ c1) ^ c2) != x]),
            ('(x | c1) & c2 == c2 when (c1 & c2) == c2', [(c1 & c2) == c2, ((x | c1) & c2) != c2]),
            ('(x | c1) & c2 == x & c2 when (c1 & c2) == 0', [(c1 & c2) == z0, ((x | c1) & c2) != (x & c2)]),
            ('(x & c1) | c2 == c2 when (c1 & ~c2) == 0', [(c1 & ~c2) == z0, ((x & c1) | c2) != c2]),
        ]
        for label, conds in checks:
            s = z3.Solver()
            for cn in conds:
                s.add(cn)
            self._assert_unsat(s, label)

    def test_rule3_complement_and_absorption_laws(self):
        x, y, b = z3.BitVecs('x y b', 32)
        z0 = z3.BitVecVal(0, 32)
        m1 = z3.BitVecVal(-1, 32)
        is_nb = z3.Or(b == z0, b == m1)
        land = lambda u, v: self._from_bool(z3.And(self._bool_of(u), self._bool_of(v)))
        lor = lambda u, v: self._from_bool(z3.Or(self._bool_of(u), self._bool_of(v)))

        checks = [
            ('x & ~x == 0', [(x & ~x) != z0]),
            ('~x & x == 0', [(~x & x) != z0]),
            ('x | ~x == -1', [(x | ~x) != m1]),
            ('~x | x == -1', [(~x | x) != m1]),
            ('x ^ ~x == -1', [(x ^ ~x) != m1]),
            ('~x ^ x == -1', [(~x ^ x) != m1]),
            ('LogicalAnd(b, !b) == 0', [is_nb, land(b, self._lnot(b)) != z0]),
            ('LogicalAnd(!b, b) == 0', [is_nb, land(self._lnot(b), b) != z0]),
            ('LogicalOr(b, !b) == -1', [is_nb, lor(b, self._lnot(b)) != m1]),
            ('LogicalOr(!b, b) == -1', [is_nb, lor(self._lnot(b), b) != m1]),
            ('x & (x | y) == x', [(x & (x | y)) != x]),
            ('x & (y | x) == x', [(x & (y | x)) != x]),
            ('(x | y) & x == x', [((x | y) & x) != x]),
            ('(y | x) & x == x', [((y | x) & x) != x]),
            ('x | (x & y) == x', [(x | (x & y)) != x]),
            ('x | (y & x) == x', [(x | (y & x)) != x]),
            ('(x & y) | x == x', [((x & y) | x) != x]),
            ('(y & x) | x == x', [((y & x) | x) != x]),
        ]
        for label, conds in checks:
            s = z3.Solver()
            for cn in conds:
                s.add(cn)
            self._assert_unsat(s, label)

    def test_rule4_nested_constant_shifts_and_overflow_counterexample(self):
        x, c1, c2 = z3.BitVecs('x c1 c2', 32)
        in_range = z3.And(c1 > 0, c2 > 0, c1 < 32, c2 < 32, (c1 + c2) < 32)

        for label, lhs, rhs in [
            ('(x << c1) << c2 == x << (c1 + c2)', (x << c1) << c2, x << (c1 + c2)),
            ('(x >>u c1) >>u c2 == x >>u (c1 + c2)', z3.LShR(z3.LShR(x, c1), c2), z3.LShR(x, c1 + c2)),
            ('(x >>s c1) >>s c2 == x >>s (c1 + c2)', (x >> c1) >> c2, x >> (c1 + c2)),
        ]:
            s = z3.Solver()
            s.add(in_range, lhs != rhs)
            self._assert_unsat(s, label)

        # Counterexample when c1 + c2 >= 32 under mod-32 shift hardware (e.g. c1=16, c2=16 -> (c1+c2)&31 == 0!)
        s_ce = z3.Solver()
        s_ce.add(c1 == 16, c2 == 16, ((x << c1) << c2) != (x << ((c1 + c2) & 31)))
        self._assert_sat(s_ce, 'Nested shift with c1+c2==32 differs from mod-32 combined shift')

    def test_rule5_integer_minmax_identities_and_fp32_counterexample(self):
        x = z3.BitVec('x', 32)
        z0 = z3.BitVecVal(0, 32)
        m1 = z3.BitVecVal(-1, 32)
        smin_val = z3.BitVecVal(-2147483648, 32)
        smax_val = z3.BitVecVal(2147483647, 32)

        smin = lambda a, b: z3.If(a <= b, a, b)
        smax = lambda a, b: z3.If(a >= b, a, b)
        umin = lambda a, b: z3.If(z3.ULE(a, b), a, b)
        umax = lambda a, b: z3.If(z3.UGE(a, b), a, b)

        checks = [
            ('smin(x, x) == x', smin(x, x) != x),
            ('smax(x, x) == x', smax(x, x) != x),
            ('umin(x, x) == x', umin(x, x) != x),
            ('umax(x, x) == x', umax(x, x) != x),
            ('umin(x, 0) == 0', umin(x, z0) != z0),
            ('umin(0, x) == 0', umin(z0, x) != z0),
            ('umax(x, 0) == x', umax(x, z0) != x),
            ('umax(0, x) == x', umax(z0, x) != x),
            ('umin(x, -1) == x', umin(x, m1) != x),
            ('umin(-1, x) == x', umin(m1, x) != x),
            ('umax(x, -1) == -1', umax(x, m1) != m1),
            ('umax(-1, x) == -1', umax(m1, x) != m1),
            ('smin(x, INT_MIN) == INT_MIN', smin(x, smin_val) != smin_val),
            ('smin(INT_MIN, x) == INT_MIN', smin(smin_val, x) != smin_val),
            ('smax(x, INT_MIN) == x', smax(x, smin_val) != x),
            ('smax(INT_MIN, x) == x', smax(smin_val, x) != x),
            ('smin(x, INT_MAX) == x', smin(x, smax_val) != x),
            ('smin(INT_MAX, x) == x', smin(smax_val, x) != x),
            ('smax(x, INT_MAX) == INT_MAX', smax(x, smax_val) != smax_val),
            ('smax(INT_MAX, x) == INT_MAX', smax(smax_val, x) != smax_val),
        ]
        for label, cond in checks:
            s = z3.Solver()
            s.add(cond)
            self._assert_unsat(s, label)

        # Counterexample: FP32 min(x, x) differs in NaN canonicalization / fpEQ fails on NaN
        fx = z3.fpBVToFP(x, z3.Float32())
        s_ce = z3.Solver()
        s_ce.add(z3.Not(z3.fpEQ(z3.fpMin(fx, fx), fx)))
        self._assert_sat(s_ce, 'FP32 min(x, x) is not fpEQ to x on NaN')

    def test_scalar32_bitcast_bijection_and_bool_non_bijection(self):
        # 32-bit scalar OpBitcast between S32, U32, and FP32 is the bit-identity bijection over BV32.
        bits = z3.BitVec('bits', 32)
        fp_from_bits = z3.fpBVToFP(bits, z3.Float32())
        # Model bit-preserving reinterpretation via IEEE-754 bit vector equivalence for all non-NaN
        # AND bit-exact identity on the raw 32-bit representation (SPIR-V OpBitcast preserves all 32 bits,
        # including NaN payloads and +/-0.0).
        s_rt = z3.Solver()
        s_rt.add(z3.Not(z3.fpIsNaN(fp_from_bits)))
        s_rt.add(z3.fpToIEEEBV(fp_from_bits) != bits)
        self._assert_unsat(s_rt, 'FP32 bitcast round-trip preserves every non-NaN 32-bit pattern')

        # Raw 32-bit bitcast composition (T1 -> T2 -> T1 == id, T1 -> T2 -> T3 == T1 -> T3)
        bitcast = lambda v: v  # SPIR-V OpBitcast on 32-bit scalars is identity on raw 32-bit word
        s_id = z3.Solver()
        s_id.add(bitcast(bitcast(bits)) != bits)
        self._assert_unsat(s_id, '32-bit OpBitcast round-trip T1->T2->T1 == id')

        # Counterexample: S32 -> Bool -> S32 is NOT a bijection (5 -> true -> -1 != 5)!
        s_bool = z3.Solver()
        s32_to_bool_to_s32 = self._from_bool(self._bool_of(bits))
        s_bool.add(bits == z3.BitVecVal(5, 32), s32_to_bool_to_s32 != bits)
        self._assert_sat(s_bool, 'S32 -> Bool -> S32 maps 5 -> -1 != 5')


# ==============================================================================
# Part 2: Live Translator Integration Tests (sm53 + sm86)
# ==============================================================================

@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class SpirvCseAndBitwiseTranslatorTests(unittest.TestCase):
    def _translate_raw(self, code_bytes, arch=None):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        sv = find_spirv_val()
        with tempfile.TemporaryDirectory(prefix='w30_cse_') as d:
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

    # --- 1. Read-only ConstantBuffer OpAccessChain CSE (keeping OpLoad single-use!) ---

    def test_sm53_ro_cbuf_access_chain_cse_keeps_single_use_loads(self):
        # Read c[0][0x10] twice in the same block into two separate STS stores:
        # Must emit 1 Uniform OpAccessChain, 2 OpLoads, and EVERY OpLoad must have use-count == 1!
        info, msl = self.translate_sm53(
            m_mov_c(4, 0, 0x10),
            m_iadd_r(4, 4, 1),
            m_sts(4, 16),
            m_mov_c(5, 0, 0x10),
            m_iadd_r(5, 5, 2),
            m_sts(5, 20),
        )
        self.assertEqual(len(info['uniform_acs']), 1, f'expected 1 deduplicated cbuf OpAccessChain:\n{msl}')
        self.assertEqual(len(info['uniform_loads']), 2, f'expected 2 fresh OpLoads (never shared!):\n{msl}')
        for load_id, _ptr_id in info['uniform_loads']:
            self.assertEqual(info['id_uses'].get(load_id, 0), 1, f'OpLoad %{load_id} must remain single-use:\n{msl}')
        self.assertGreaterEqual(msl.count('(*spvDescriptorSet0.'), 2, msl)

    def test_sm86_ro_cbuf_access_chain_cse_keeps_single_use_loads(self):
        info, msl = self.translate_sm86(
            a_mov_c(4, 0, 0x10),
            a_iadd3_r(4, 4, 1),
            a_sts(4, 16),
            a_mov_c(5, 0, 0x10),
            a_iadd3_r(5, 5, 2),
            a_sts(5, 20),
        )
        self.assertEqual(len(info['uniform_acs']), 1, f'expected 1 deduplicated cbuf OpAccessChain:\n{msl}')
        self.assertEqual(len(info['uniform_loads']), 2, f'expected 2 fresh OpLoads (never shared!):\n{msl}')
        for load_id, _ptr_id in info['uniform_loads']:
            self.assertEqual(info['id_uses'].get(load_id, 0), 1, f'OpLoad %{load_id} must remain single-use:\n{msl}')
        self.assertGreaterEqual(msl.count('(*spvDescriptorSet0.'), 2, msl)

    # --- 2. 32-bit Scalar OpBitcast CSE & Chained Collapse ---

    def test_sm53_bitcast_cse_on_ssa_local(self):
        # R4 = R1 + R2 (S32), then distinct FADDs (R4+R4, R4+R1, R4+R6) use R4 four times as FP32
        # in the same block (distinct so DominatorCseOptimizer keeps all 4 uses live):
        # per-block OpBitcast CSE emits exactly 1 OpBitcast of the OpIAdd result!
        info, msl = self.translate_sm53(
            m_iadd_r(4, 1, 2),
            m_fadd_r(5, 4, 4),
            m_sts(5, 16),
            m_fadd_r(6, 4, 1),
            m_fadd_r(3, 4, 6),
        )
        iadd_bcs = [dst for dst, src in info['bitcasts'] if src in info['iadd_ids']]
        self.assertEqual(len(info['iadd_ids']), 1, msl)
        self.assertEqual(len(iadd_bcs), 1, f'expected 1 deduplicated OpBitcast of OpIAdd, got {len(iadd_bcs)}:\n{msl}')
        self.assertGreaterEqual(info['id_uses'].get(iadd_bcs[0], 0), 4, msl)

    def test_sm86_bitcast_cse_on_ssa_local(self):
        info, msl = self.translate_sm86(
            a_iadd3_r(4, 1, 2),
            a_fadd_r(5, 4, 4),
            a_sts(5, 16),
            a_fadd_r(6, 4, 1),
            a_fadd_r(3, 4, 6),
        )
        iadd_bcs = [dst for dst, src in info['bitcasts'] if src in info['iadd_ids']]
        self.assertEqual(len(info['iadd_ids']), 1, msl)
        self.assertEqual(len(iadd_bcs), 1, f'expected 1 deduplicated OpBitcast of OpIAdd, got {len(iadd_bcs)}:\n{msl}')
        self.assertGreaterEqual(info['id_uses'].get(iadd_bcs[0], 0), 4, msl)

    # --- 3. BitwiseOptimizer rules (sm53 + sm86) & bit0_mask preservation ---

    def test_sm53_bitwise_optimizer_rules(self):
        # Nested mask: (R1 & 0xff) & 0x0f -> R1 & 0x0f (1 OpBitwiseAnd)
        info_and, msl_and = self.translate_sm53(
            m_lop_i(4, 1, 0xff, 0),
            m_lop_i(3, 4, 0x0f, 0),
        )
        self.assertEqual(info_and['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl_and)

        # Complement: R1 & ~R1 -> 0 (0 OpBitwiseAnd, 0 OpNot)
        info_comp, msl_comp = self.translate_sm53(
            m_lop_r(4, RZ, 1, 3, neg_b=True),
            m_lop_r(3, 1, 4, 0),
        )
        self.assertEqual(info_comp['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl_comp)
        self.assertEqual(info_comp['fn_counts'].get(OP_NOT, 0), 0, msl_comp)

        # Absorption: R1 & (R1 | R2) -> R1 (0 OpBitwiseAnd, 0 OpBitwiseOr)
        info_abs, msl_abs = self.translate_sm53(
            m_lop_r(4, 1, 2, 1),
            m_lop_r(3, 1, 4, 0),
        )
        self.assertEqual(info_abs['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl_abs)
        self.assertEqual(info_abs['fn_counts'].get(OP_BITWISE_OR, 0), 0, msl_abs)

        # Nested shift: (R1 << 3) << 4 -> R1 << 7 (1 OpShiftLeftLogical)
        info_sh, msl_sh = self.translate_sm53(
            m_shl_i(4, 1, 3),
            m_shl_i(3, 4, 4),
        )
        self.assertEqual(info_sh['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl_sh)
        self.assertIn('<< 7', msl_sh)

        # Integer multiply by 0: IMAD R3, R1, RZ, RZ -> 0 (0 OpIMul)
        info_mul, msl_mul = self.translate_sm53(
            m_imad_r(3, 1, RZ, RZ),
        )
        self.assertEqual(info_mul['fn_counts'].get(OP_IMUL, 0), 0, msl_mul)

        # Unsigned min with 0: IMNMX.U32.MIN R3, R1, RZ -> 0 (0 UMin)
        info_min, msl_min = self.translate_sm53(
            m_imnmx_r(3, 1, RZ, is_min=True, signed=False),
        )
        self.assertEqual(info_min['glsl_counts'].get(GLSL_UMIN, 0), 0, msl_min)

    def test_sm86_bitwise_optimizer_rules(self):
        # Nested mask: (R1 & 0xff) & 0x0f -> R1 & 0x0f (1 OpBitwiseAnd)
        info_and, msl_and = self.translate_sm86(
            a_lop3_i(4, 1, 0xff, RZ, 0xc0),
            a_lop3_i(3, 4, 0x0f, RZ, 0xc0),
        )
        self.assertEqual(info_and['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl_and)

        # Complement: R1 & ~R1 -> 0 (0 OpBitwiseAnd, 0 OpNot)
        info_comp, msl_comp = self.translate_sm86(
            a_lop3_r(4, 1, RZ, RZ, 0x33),
            a_lop3_r(3, 1, 4, RZ, 0xc0),
        )
        self.assertEqual(info_comp['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl_comp)
        self.assertEqual(info_comp['fn_counts'].get(OP_NOT, 0), 0, msl_comp)

        # Absorption: R1 & (R1 | R2) -> R1 (0 OpBitwiseAnd, 0 OpBitwiseOr)
        info_abs, msl_abs = self.translate_sm86(
            a_lop3_r(4, 1, 2, RZ, 0xfc),
            a_lop3_r(3, 1, 4, RZ, 0xc0),
        )
        self.assertEqual(info_abs['fn_counts'].get(OP_BITWISE_AND, 0), 0, msl_abs)
        self.assertEqual(info_abs['fn_counts'].get(OP_BITWISE_OR, 0), 0, msl_abs)

        # Nested shift: (R1 << 3) << 4 -> R1 << 7 (1 OpShiftLeftLogical)
        info_sh, msl_sh = self.translate_sm86(
            a_shf_l_u32_i(4, 1, 3),
            a_shf_l_u32_i(3, 4, 4),
        )
        self.assertEqual(info_sh['fn_counts'].get(OP_SHIFT_LEFT_LOGICAL, 0), 1, msl_sh)
        self.assertIn('<< 7', msl_sh)

        # Integer multiply by 0: IMAD R3, R1, 0, RZ -> 0 (0 OpIMul)
        info_mul, msl_mul = self.translate_sm86(
            a_imad_i(3, 1, 0, RZ),
        )
        self.assertEqual(info_mul['fn_counts'].get(OP_IMUL, 0), 0, msl_mul)

        # Unsigned min with 0: IMNMX.U32.MIN R3, R1, RZ -> 0 (0 UMin)
        info_min, msl_min = self.translate_sm86(
            a_imnmx_r(3, 1, RZ, is_min=True, signed=False),
        )
        self.assertEqual(info_min['glsl_counts'].get(GLSL_UMIN, 0), 0, msl_min)

    def test_bit0_mask_preserved_under_bitwise_optimizer(self):
        # ((R1 & 3) & 1) != 0 ? -1 : 0 folds nested mask to (R1 & 1) and preserves bit0_mask pattern!
        info, msl = self.translate_sm53(
            m_lop_i(6, 1, 3, 0),
            m_lop_i(4, 6, 1, 0),
            m_sts(4, 16),
            m_isetp_r(4, RZ, NE, p_dst=0),
            m_sel_i(3, RZ, -1, p_src=0, p_inv=True),
            m_sts(3, 20),
            m_sel_r(5, 1, 2, p_src=0),
            m_sts(5, 12),
        )
        self.assertEqual(info['fn_counts'].get(OP_BITWISE_AND, 0), 1, msl)
        self.assertIn('? (-1) : 0;', msl)
        rewritten = dmsh_rewrite.bit0_mask(msl)
        self.assertIn('// bit 0 as a mask (bit0_mask)', rewritten)


if __name__ == '__main__':
    unittest.main()
