#!/usr/bin/env python3
"""Wave 29 Track W29-C: Z3-proven Post-SSA AlgebraicOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed) proving UNSAT across all
   2^32 32-bit bitvectors, native booleans {-1, 0}, and IEEE-754 binary32 bit patterns:
   - Rule 1: Identical-arm ConditionalSelect (int & FP32 bit-exact; +0.0f != -0.0f counterexample)
   - Rule 2: Negated-condition ConditionalSelect for arbitrary 32-bit condition
   - Rule 3: Dominating same-condition nested ConditionalSelect (both arms)
   - Rule 4: Native-bool -1/0 ConditionalSelect (and non-bool counterexample)
   - Rule 5: Double involutions (!!b, ~~x, --x including INT_MIN 0x80000000), idempotent
     int/bitwise ops (x&x, x|x, x^x, x-x), native-bool LogicalAnd/Or/Xor, integer self-compares,
     native-bool integer compares, and FP32 NaN/Inf counterexamples for self-sub & self-cmp.
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE):
   - Maxwell `!P0` SEL removes OpLogicalNot from SPIR-V
   - Maxwell identical-arm SEL removes OpSelect from SPIR-V
   - Maxwell boolean -1/0 SEL removes redundant OpSelect / OpINotEqual
   - Maxwell double BitwiseNot and double integer Negate fold away (0 OpNot / 0 OpSNegate)
   - Maxwell bit0_mask (`((x & 1) != 0) ? -1 : 0`) is strictly preserved for dmsh_rewrite.bit0_mask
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

# SPIR-V opcode numbers
OP_SN_NEGATE = 126
OP_LOGICAL_NOT = 168
OP_SELECT = 169
OP_I_NOT_EQUAL = 171
OP_NOT = 200
OP_FUNCTION = 54
OP_FUNCTION_END = 56


def _op(top, shift, **fields):
    bit = dict(rd=0, a=8, b=20, guard=16)
    v = top << shift | PT << 16
    for k, value in fields.items():
        v |= value << bit[k]
    return v


def _imm20(val):
    u = val & 0xFFFFF
    return ((u & 0x7FFFF) << 20) | (((u >> 19) & 1) << 56)


def s2r_tid(rd):
    return _op(0xf0c8, 48) | SR_TID_X << 20 | rd


def isetp_r(a, b, cmp_code, signed=True, p_dst=0, p_in=PT, bop=0):
    return (
        _op(0x5b6, 52, a=a, b=b)
        | cmp_code << 49
        | int(signed) << 48
        | bop << 45
        | p_in << 39
        | p_dst << 3
        | PT
    )


def isetp_i(a, imm, cmp_code, signed=True, p_dst=0, p_in=PT, bop=0):
    return (
        _op(0x366, 52, a=a)
        | _imm20(imm)
        | cmp_code << 49
        | int(signed) << 48
        | bop << 45
        | p_in << 39
        | p_dst << 3
        | PT
    )


def sel_r(rd, a, b, p_src=0, p_inv=False):
    return _op(0x5ca, 52, rd=rd, a=a, b=b) | p_src << 39 | int(p_inv) << 42


def sel_i(rd, a, imm, p_src=0, p_inv=False):
    return _op(0x38a, 52, rd=rd, a=a) | _imm20(imm) | p_src << 39 | int(p_inv) << 42


def lop_r(rd, a, b, lop_code, neg_a=False, neg_b=False):
    # lop_code: 0=AND, 1=OR, 2=XOR, 3=PASS_B
    return (
        _op(0x5c4, 52, rd=rd, a=a, b=b)
        | PT << 48
        | lop_code << 41
        | int(neg_b) << 40
        | int(neg_a) << 39
    )


def lop_i(rd, a, imm, lop_code, neg_a=False, neg_b=False):
    return (
        _op(0x384, 52, rd=rd, a=a)
        | _imm20(imm)
        | PT << 48
        | lop_code << 41
        | int(neg_b) << 40
        | int(neg_a) << 39
    )


def iadd_r(rd, a, b, avg_mode=0):
    # avg_mode: 0=None, 1=NegB, 2=NegA
    return _op(0x5c1, 52, rd=rd, a=a, b=b) | avg_mode << 48


def sts(rd, offset):
    return _op(0xef58, 48, rd=rd, a=RZ) | 4 << 48 | offset << 20


def code(*insts):
    out = b''
    for k in range(0, len(insts), 3):
        out += struct.pack('<4Q', SCHED, *(tuple(insts[k:k + 3]) + (NOP, NOP))[:3])
    return out


def count_spv_fn_opcodes(spv_bytes):
    words = struct.unpack(f'<{len(spv_bytes) // 4}I', spv_bytes)
    in_fn = False
    counts = {}
    i, n = 5, len(words)
    while i < n:
        w0 = words[i]
        wc = w0 >> 16
        op = w0 & 0xFFFF
        if wc == 0 or i + wc > n:
            break
        if op == OP_FUNCTION:
            in_fn = True
        elif op == OP_FUNCTION_END:
            in_fn = False
        elif in_fn:
            counts[op] = counts.get(op, 0) + 1
        i += wc
    return counts


def find_spirv_cross():
    if sys.platform == 'win32':
        candidates = [
            os.environ.get('SPIRV_CROSS'),
            shutil.which('spirv-cross'),
        ]
    else:
        candidates = [
            os.environ.get('SPIRV_CROSS'),
            str(TOOLS / 'spirv_cross_bin/spirv-cross'),
            shutil.which('spirv-cross'),
        ]
    for c in candidates:
        if c and Path(c).exists():
            return c
    return None


@unittest.skipUnless(z3 is not None, 'z3-solver not installed')
class AlgebraicOptimizerZ3Proofs(unittest.TestCase):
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

    def test_rule1_identical_arm_select_and_signed_zero_counterexample(self):
        c, a = z3.BitVecs('c a', 32)
        s = z3.Solver()
        s.add(self._sel(c, a, a) != a)
        self._assert_unsat(s, 'Select(c, a, a) != a')

        # FP32 +0.0f vs -0.0f are numerically equal (fpEQ) but NOT bit-identical -> counterexample MUST exist!
        pos0 = z3.BitVecVal(0x00000000, 32)
        neg0 = z3.BitVecVal(0x80000000, 32)
        s_ce = z3.Solver()
        s_ce.add(z3.fpEQ(z3.fpBVToFP(pos0, z3.Float32()), z3.fpBVToFP(neg0, z3.Float32())))
        s_ce.add(self._sel(c, pos0, neg0) != pos0)
        self._assert_sat(s_ce, 'Select(c, +0.0f, -0.0f) differs from +0.0f in bits')

    def test_rule2_negated_condition_select(self):
        c, a, b = z3.BitVecs('c a b', 32)
        s = z3.Solver()
        s.add(self._sel(self._lnot(c), a, b) != self._sel(c, b, a))
        self._assert_unsat(s, 'Select(!c, a, b) != Select(c, b, a)')

        # BitwiseNot on native bool (GetPredicate emits BitwiseNot before StructuredIr)
        is_nb = z3.Or(c == 0, c == z3.BitVecVal(-1, 32))
        s2 = z3.Solver()
        s2.add(is_nb, self._sel(~c, a, b) != self._sel(c, b, a))
        self._assert_unsat(s2, 'Select(~b, a, d) != Select(b, d, a) for native bool')

        # Counterexample: BitwiseNot on arbitrary 32-bit int is NOT logical negation (e.g. c = 1, ~c = -2 != 0)
        s_ce = z3.Solver()
        s_ce.add(self._sel(~c, a, b) != self._sel(c, b, a))
        self._assert_sat(s_ce, 'Select(~x, a, b) != Select(x, b, a) for non-bool x')

    def test_rule3_dominating_nested_select(self):
        c, a, b, d = z3.BitVecs('c a b d', 32)
        s1 = z3.Solver()
        s1.add(self._sel(c, self._sel(c, a, b), d) != self._sel(c, a, d))
        self._assert_unsat(s1, 'Select(c, Select(c, a, b), d) != Select(c, a, d)')

        s2 = z3.Solver()
        s2.add(self._sel(c, a, self._sel(c, b, d)) != self._sel(c, a, d))
        self._assert_unsat(s2, 'Select(c, a, Select(c, b, d)) != Select(c, a, d)')

    def test_rule4_native_bool_select_and_non_bool_counterexample(self):
        b = z3.BitVec('b', 32)
        is_nb = z3.Or(b == 0, b == z3.BitVecVal(-1, 32))
        m1 = z3.BitVecVal(-1, 32)
        z0 = z3.BitVecVal(0, 32)

        s1 = z3.Solver()
        s1.add(is_nb, self._sel(b, m1, z0) != b)
        self._assert_unsat(s1, 'Select(b, -1, 0) != b for native bool')

        s2 = z3.Solver()
        s2.add(is_nb, self._sel(b, z0, m1) != self._lnot(b))
        self._assert_unsat(s2, 'Select(b, 0, -1) != !b for native bool')

        # Non-native-bool counterexample (e.g. b = 5)
        s_ce = z3.Solver()
        s_ce.add(self._sel(b, m1, z0) != b)
        self._assert_sat(s_ce, 'Select(x, -1, 0) != x for arbitrary 32-bit x')

    def test_rule5_involutions_bitwise_logical_and_int_compares(self):
        x, b = z3.BitVecs('x b', 32)
        is_nb = z3.Or(b == 0, b == z3.BitVecVal(-1, 32))
        m1 = z3.BitVecVal(-1, 32)
        z0 = z3.BitVecVal(0, 32)

        # Double involutions (including INT_MIN 0x80000000 for two's-complement -(-x) == x)
        checks = [
            ('!!b == b', [is_nb, self._lnot(self._lnot(b)) != b]),
            ('~~x == x', [~(~x) != x]),
            ('--x == x', [-(-x) != x]),
            ('--INT_MIN == INT_MIN', [-(-z3.BitVecVal(0x80000000, 32)) != z3.BitVecVal(0x80000000, 32)]),
            ('x & x == x', [(x & x) != x]),
            ('x | x == x', [(x | x) != x]),
            ('x ^ x == 0', [(x ^ x) != z0]),
            ('x - x == 0', [(x - x) != z0]),
        ]
        # LogicalAnd / LogicalOr / LogicalExclusiveOr
        land = lambda u, v: self._from_bool(z3.And(self._bool_of(u), self._bool_of(v)))
        lor = lambda u, v: self._from_bool(z3.Or(self._bool_of(u), self._bool_of(v)))
        lxor = lambda u, v: self._from_bool(z3.Xor(self._bool_of(u), self._bool_of(v)))

        checks += [
            ('b && b == b', [is_nb, land(b, b) != b]),
            ('b && -1 == b', [is_nb, land(b, m1) != b]),
            ('-1 && b == b', [is_nb, land(m1, b) != b]),
            ('x && 0 == 0', [land(x, z0) != z0]),
            ('0 && x == 0', [land(z0, x) != z0]),
            ('b || b == b', [is_nb, lor(b, b) != b]),
            ('b || 0 == b', [is_nb, lor(b, z0) != b]),
            ('0 || b == b', [is_nb, lor(z0, b) != b]),
            ('x || -1 == -1', [lor(x, m1) != m1]),
            ('-1 || x == -1', [lor(m1, x) != m1]),
            ('x ^^ x == 0', [lxor(x, x) != z0]),
            ('b ^^ 0 == b', [is_nb, lxor(b, z0) != b]),
            ('0 ^^ b == b', [is_nb, lxor(z0, b) != b]),
            ('b ^^ -1 == !b', [is_nb, lxor(b, m1) != self._lnot(b)]),
            ('-1 ^^ b == !b', [is_nb, lxor(m1, b) != self._lnot(b)]),
        ]

        # Integer self-comparisons
        checks += [
            ('x == x', [self._from_bool(x == x) != m1]),
            ('x <=s x', [self._from_bool(x <= x) != m1]),
            ('x <=u x', [self._from_bool(z3.ULE(x, x)) != m1]),
            ('x >=s x', [self._from_bool(x >= x) != m1]),
            ('x >=u x', [self._from_bool(z3.UGE(x, x)) != m1]),
            ('x != x', [self._from_bool(x != x) != z0]),
            ('x <s x', [self._from_bool(x < x) != z0]),
            ('x <u x', [self._from_bool(z3.ULT(x, x)) != z0]),
            ('x >s x', [self._from_bool(x > x) != z0]),
            ('x >u x', [self._from_bool(z3.UGT(x, x)) != z0]),
        ]

        # Native-bool integer comparisons (both orders)
        checks += [
            ('b != 0 == b', [is_nb, self._from_bool(b != z0) != b]),
            ('0 != b == b', [is_nb, self._from_bool(z0 != b) != b]),
            ('b == -1 == b', [is_nb, self._from_bool(b == m1) != b]),
            ('-1 == b == b', [is_nb, self._from_bool(m1 == b) != b]),
            ('b == 0 == !b', [is_nb, self._from_bool(b == z0) != self._lnot(b)]),
            ('0 == b == !b', [is_nb, self._from_bool(z0 == b) != self._lnot(b)]),
            ('b != -1 == !b', [is_nb, self._from_bool(b != m1) != self._lnot(b)]),
            ('-1 != b == !b', [is_nb, self._from_bool(m1 != b) != self._lnot(b)]),
        ]

        for label, constraints in checks:
            s = z3.Solver()
            for cn in constraints:
                s.add(cn)
            self._assert_unsat(s, label)

        # Counterexamples proving why non-bool !!x and FP32 self-sub / self-compare are UNSAFE!
        s_nb = z3.Solver()
        s_nb.add(self._lnot(self._lnot(x)) != x)
        self._assert_sat(s_nb, '!!x != x for non-bool x')

        fx = z3.fpBVToFP(x, z3.Float32())
        fzero = z3.fpBVToFP(z3.BitVecVal(0, 32), z3.Float32())
        s_fsub = z3.Solver()
        s_fsub.add(z3.Not(z3.fpEQ(z3.fpSub(z3.RNE(), fx, fx), fzero)))
        self._assert_sat(s_fsub, 'FP32 x - x != 0 on NaN/Inf')

        s_feq = z3.Solver()
        s_feq.add(z3.Not(z3.fpEQ(fx, fx)))
        self._assert_sat(s_feq, 'FP32 x == x is false on NaN')

        s_fle = z3.Solver()
        s_fle.add(z3.Not(z3.fpLEQ(fx, fx)))
        self._assert_sat(s_fle, 'FP32 x <= x is false on NaN')


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class AlgebraicOptimizerTranslatorTests(unittest.TestCase):
    def translate(self, *body):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        with tempfile.TemporaryDirectory(prefix='w29_alg_') as d:
            work = Path(d)
            (work / 'k.bin').write_bytes(code(s2r_tid(1), s2r_tid(2), s2r_tid(3), *body, sts(3, 8), EXIT))
            (work / 'jobs.json').write_text(json.dumps([dict(
                key='k', stage='cs', code=str(work / 'k.bin'),
                tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], debug=True, shared=0x1000,
            )]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            spv_path = work / 'k.spv'
            self.assertTrue(spv_path.exists(), r.stdout + r.stderr)
            spv_bytes = spv_path.read_bytes()
            import dmsh_geometry
            dmsh_geometry.flatten_sets(spv_path)
            r = subprocess.run(
                [sc, '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(spv_path)],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            return count_spv_fn_opcodes(spv_bytes), r.stdout

    def test_negated_predicate_sel_removes_logical_not(self):
        # ISETP.LT P0, R1, R2; SEL R3, R3, 7, !P0 -> Rule 2 swaps arms and eliminates OpLogicalNot!
        # (Unrelated arms R3/7 keep 1 surviving OpSelect without triggering W32 SMin/SMax folding.)
        ops, msl = self.translate(
            isetp_r(1, 2, LT, p_dst=0),
            sel_i(3, 3, 7, p_src=0, p_inv=True),
        )
        self.assertEqual(ops.get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertEqual(ops.get(OP_SELECT, 0), 1, msl)

    def test_identical_arm_sel_removes_select(self):
        # ISETP.LT P0, R1, R2; SEL R3, R1, R1, P0 -> Rule 1 folds straight to R1!
        ops, msl = self.translate(
            isetp_r(1, 2, LT, p_dst=0),
            sel_r(3, 1, 1, p_src=0),
        )
        self.assertEqual(ops.get(OP_SELECT, 0), 0, msl)

    def test_native_bool_select_minus1_0_removes_select_and_inequal(self):
        # ISETP.LT P0, R1, R2; SEL R4, -1, 0, P0 (via SEL R4, RZ, -1, !P0); ISETP.NE P1, R4, RZ; SEL R3, R3, 7, P1
        # Rule 2 flips SEL(not P0, 0, -1) -> SEL(P0, -1, 0); Rule 4 folds SEL(P0, -1, 0) -> P0;
        # Rule 5 folds P0 != 0 -> P0 -> only 1 OpSelect remains (the final R3/7 select), 0 OpLogicalNot, 0 OpINotEqual!
        ops, msl = self.translate(
            isetp_r(1, 2, LT, p_dst=0),
            sel_i(4, RZ, -1, p_src=0, p_inv=True),
            isetp_r(4, RZ, NE, p_dst=1),
            sel_i(3, 3, 7, p_src=1),
        )
        self.assertEqual(ops.get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertEqual(ops.get(OP_I_NOT_EQUAL, 0), 0, msl)
        self.assertEqual(ops.get(OP_SELECT, 0), 1, msl)

    def test_double_bitwise_not_and_double_int_negate_fold_away(self):
        # LOP.PASS_B R4, ~R1; LOP.PASS_B R3, ~R4 -> 0 OpNot
        ops_not, msl_not = self.translate(
            lop_r(4, RZ, 1, 3, neg_b=True),
            lop_r(3, RZ, 4, 3, neg_b=True),
        )
        self.assertEqual(ops_not.get(OP_NOT, 0), 0, msl_not)

        # IADD R4, RZ, -R1; IADD R3, RZ, -R4 -> 0 OpSNegate
        ops_neg, msl_neg = self.translate(
            iadd_r(4, RZ, 1, avg_mode=1),
            iadd_r(3, RZ, 4, avg_mode=1),
        )
        self.assertEqual(ops_neg.get(OP_SN_NEGATE, 0), 0, msl_neg)

    def test_bit0_mask_preserved_for_dmsh_rewrite(self):
        # LOP.AND R4, R1, 1; ISETP.NE P0, R4, RZ; SEL R3, RZ, -1, !P0; plus extra uses of R4, P0, R3
        # Rule 2 normalizes SEL(!P0, 0, -1) -> SEL(P0, -1, 0), then Rule 4 MUST skip IsBit0Test(P0),
        # keeping `int _a = ... & 1; bool _b = _a != 0; int _c = _b ? (-1) : 0;` intact so
        # dmsh_rewrite.bit0_mask rewrites it to `= -_a;`.
        ops, msl = self.translate(
            lop_i(4, 1, 1, 0),
            sts(4, 16),
            isetp_r(4, RZ, NE, p_dst=0),
            sel_i(3, RZ, -1, p_src=0, p_inv=True),
            sts(3, 20),
            sel_r(5, 1, 2, p_src=0),
            sts(5, 12),
        )
        self.assertEqual(ops.get(OP_LOGICAL_NOT, 0), 0, msl)
        self.assertEqual(ops.get(OP_SELECT, 0), 2, msl)
        self.assertIn('? (-1) : 0;', msl)
        rewritten = dmsh_rewrite.bit0_mask(msl)
        self.assertIn('// bit 0 as a mask (bit0_mask)', rewritten)


if __name__ == '__main__':
    unittest.main()
