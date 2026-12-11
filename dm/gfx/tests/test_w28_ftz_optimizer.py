#!/usr/bin/env python3
"""Wave 28 Track W28-C: Z3-proven Post-SSA FtzOptimizer tests.

1. Formal Z3 SMT proofs (skipped cleanly if z3 is not installed) proving across all 2^32
   IEEE-754 binary32 values (NaN, +/-Inf, +/-0.0, all subnormals, boundary normals):
   - All 6 ordered zero-compare collapses (for both +0.0f and -0.0f, and both operand orders)
   - IsNan(ftz(x)) == IsNan(x)
   - Normal non-zero constant compare unwrap (|c| >= FLT_MIN, non-NaN) for all 6 compares & both orders
   - Denorm-free source property for ConvertS32ToFP32, ConvertU32ToFP32, UnpackHalf2x16, and ftz(ftz(x))
2. Offline translator integration tests (guarded by DMSH_TEST_XLATE):
   - FSETP.GT.FTZ x, RZ -> 0 ConditionalSelect ('? 0.0 :') and 0 'abs('
   - FSETP.LT.FTZ x, RZ -> '-1.17549435' with 0 '? 0.0 :' and 0 'abs('
   - All 6 ordered zero-compares collapse cleanly with 0 '? 0.0 :'
   - Per-block CSE deduplicates duplicate FlushDenormal on the same R1 (2 flushes -> 1)
   - FSETP.NEU.FTZ x, x preserves 'isnan('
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

POS_FLT_MIN_STR = '1.17549435'
NEG_FLT_MIN_STR = '-1.17549435'

PT, RZ = 7, 255
LT, EQ, LE, GT, NE, GE, NEU = 1, 2, 3, 4, 5, 6, 13
SCHED = 0x001f8000fc0007e0
NOP = 0x50b0000000070f00
EXIT = 0xe30000000007000f
SR_TID_X = 0x21


def _op(top, shift, **fields):
    bit = dict(rd=0, a=8, b=20, guard=16)
    v = top << shift | PT << 16
    for k, value in fields.items():
        v |= value << bit[k]
    return v


def s2r_tid(rd):
    return _op(0xf0c8, 48) | SR_TID_X << 20 | rd


def fsetp(a, b, cmp_code, ftz=True, p_dst=0, p_in=PT, bop=0):
    # FSETP.<cmp>.<bop> p_dst, PT, a, b, p_in (bop: 0=AND, 1=OR, 2=XOR)
    return (
        _op(0x5bb, 52, a=a, b=b)
        | cmp_code << 48
        | int(ftz) << 47
        | bop << 45
        | p_in << 39
        | p_dst << 3
        | PT
    )


def sel(rd, a, b, p_src=0):
    return _op(0x5ca, 52, rd=rd, a=a, b=b) | p_src << 39


def sts(rd, offset):
    return _op(0xef58, 48, rd=rd, a=RZ) | 4 << 48 | offset << 20


def code(*insts):
    out = b''
    for k in range(0, len(insts), 3):
        out += struct.pack('<4Q', SCHED, *(tuple(insts[k:k + 3]) + (NOP, NOP))[:3])
    return out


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
class FtzOptimizerZ3Proofs(unittest.TestCase):
    def _ftz(self, x):
        flt_min = z3.fpBVToFP(z3.BitVecVal(0x00800000, 32), z3.Float32())
        pos_zero = z3.fpBVToFP(z3.BitVecVal(0x00000000, 32), z3.Float32())
        return z3.If(z3.fpLT(z3.fpAbs(x), flt_min), pos_zero, x)

    def _assert_unsat(self, solver, msg):
        res = solver.check()
        self.assertEqual(res, z3.unsat, f'{msg}: counterexample = {solver.model() if res == z3.sat else res}')

    def test_zero_compare_collapses_all_6_both_zeros_both_orders(self):
        xbits = z3.BitVec('xbits', 32)
        x = z3.fpBVToFP(xbits, z3.Float32())
        fx = self._ftz(x)
        pos_min = z3.fpBVToFP(z3.BitVecVal(0x00800000, 32), z3.Float32())
        neg_min = z3.fpBVToFP(z3.BitVecVal(0x80800000, 32), z3.Float32())

        # Ordered FP32 comparisons (matching SPIR-V OpFOrd* emitted by Ryujinx):
        def ord_eq(a, b): return z3.fpEQ(a, b)
        def ord_ne(a, b): return z3.And(z3.Not(z3.fpIsNaN(a)), z3.Not(z3.fpIsNaN(b)), z3.Not(z3.fpEQ(a, b)))
        def ord_gt(a, b): return z3.fpGT(a, b)
        def ord_lt(a, b): return z3.fpLT(a, b)
        def ord_ge(a, b): return z3.fpGEQ(a, b)
        def ord_le(a, b): return z3.fpLEQ(a, b)

        rewrites = [
            ('eq', ord_eq, ord_eq, z3.fpLT(z3.fpAbs(x), pos_min)),
            ('ne', ord_ne, ord_ne, z3.fpGEQ(z3.fpAbs(x), pos_min)),
            ('gt', ord_gt, ord_lt, z3.fpGEQ(x, pos_min)),
            ('lt', ord_lt, ord_gt, z3.fpLEQ(x, neg_min)),
            ('ge', ord_ge, ord_le, z3.fpGT(x, neg_min)),
            ('le', ord_le, ord_ge, z3.fpLT(x, pos_min)),
        ]
        for zlabel, zbits in (('+0.0', 0x00000000), ('-0.0', 0x80000000)):
            zval = z3.fpBVToFP(z3.BitVecVal(zbits, 32), z3.Float32())
            for name, cmp_fwd, cmp_rev, target in rewrites:
                s = z3.Solver()
                s.add(cmp_fwd(fx, zval) != target)
                self._assert_unsat(s, f'fwd {name} against {zlabel}')

                s_rev = z3.Solver()
                s_rev.add(cmp_rev(zval, fx) != target)
                self._assert_unsat(s_rev, f'rev {name} against {zlabel}')

    def test_isnan_unwrap_and_ftz_idempotence(self):
        xbits = z3.BitVec('xbits', 32)
        x = z3.fpBVToFP(xbits, z3.Float32())
        fx = self._ftz(x)

        s_nan = z3.Solver()
        s_nan.add(z3.fpIsNaN(fx) != z3.fpIsNaN(x))
        self._assert_unsat(s_nan, 'IsNan(ftz(x)) != IsNan(x)')

        s_idem = z3.Solver()
        ffx = self._ftz(fx)
        # Bit-identical across all non-NaN and NaN equivalence
        s_idem.add(z3.Or(
            z3.fpIsNaN(ffx) != z3.fpIsNaN(fx),
            z3.And(z3.Not(z3.fpIsNaN(fx)), z3.fpToIEEEBV(ffx) != z3.fpToIEEEBV(fx)),
        ))
        self._assert_unsat(s_idem, 'ftz(ftz(x)) != ftz(x)')

    def test_normal_nonzero_const_compare_unwrap(self):
        xbits = z3.BitVec('xbits', 32)
        cbits = z3.BitVec('cbits', 32)
        x = z3.fpBVToFP(xbits, z3.Float32())
        c = z3.fpBVToFP(cbits, z3.Float32())
        fx = self._ftz(x)

        is_normal_nonzero = z3.And(
            (cbits & z3.BitVecVal(0x7f800000, 32)) != z3.BitVecVal(0, 32),
            z3.ULE(cbits & z3.BitVecVal(0x7fffffff, 32), z3.BitVecVal(0x7f800000, 32)),
        )

        def ord_eq(a, b): return z3.fpEQ(a, b)
        def ord_ne(a, b): return z3.And(z3.Not(z3.fpIsNaN(a)), z3.Not(z3.fpIsNaN(b)), z3.Not(z3.fpEQ(a, b)))
        cmps = [
            ('eq', ord_eq),
            ('ne', ord_ne),
            ('lt', z3.fpLT),
            ('le', z3.fpLEQ),
            ('gt', z3.fpGT),
            ('ge', z3.fpGEQ),
        ]
        for name, fn in cmps:
            s1 = z3.Solver()
            s1.add(is_normal_nonzero)
            s1.add(fn(fx, c) != fn(x, c))
            self._assert_unsat(s1, f'normal const fwd {name}')

            s2 = z3.Solver()
            s2.add(is_normal_nonzero)
            s2.add(fn(c, fx) != fn(c, x))
            self._assert_unsat(s2, f'normal const rev {name}')

    def test_denorm_free_producers(self):
        # ConvertS32ToFP32: never produces an FP32 subnormal or -0.0
        si = z3.BitVec('si', 32)
        sf = z3.fpSignedToFP(z3.RNE(), si, z3.Float32())
        s1 = z3.Solver()
        s1.add(z3.Or(z3.fpIsSubnormal(sf), z3.fpToIEEEBV(self._ftz(sf)) != z3.fpToIEEEBV(sf)))
        self._assert_unsat(s1, 'ConvertS32ToFP32 denorm-free')

        # ConvertU32ToFP32: never produces an FP32 subnormal or -0.0
        ui = z3.BitVec('ui', 32)
        uf = z3.fpUnsignedToFP(z3.RNE(), ui, z3.Float32())
        s2 = z3.Solver()
        s2.add(z3.Or(z3.fpIsSubnormal(uf), z3.fpToIEEEBV(self._ftz(uf)) != z3.fpToIEEEBV(uf)))
        self._assert_unsat(s2, 'ConvertU32ToFP32 denorm-free')

        # UnpackHalf2x16: never produces an FP32 subnormal (smallest FP16 subnormal is 2^-24 >> 2^-126)
        hbits = z3.BitVec('hbits', 16)
        hf = z3.fpToFP(z3.RNE(), z3.fpBVToFP(hbits, z3.Float16()), z3.Float32())
        s3 = z3.Solver()
        s3.add(z3.fpIsSubnormal(hf))
        self._assert_unsat(s3, 'UnpackHalf2x16 never FP32 subnormal')


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class FtzOptimizerTranslatorTests(unittest.TestCase):
    def msl(self, *body):
        sc = find_spirv_cross()
        if not sc:
            self.skipTest('spirv-cross not found')
        with tempfile.TemporaryDirectory(prefix='w28_ftz_') as d:
            work = Path(d)
            (work / 'k.bin').write_bytes(code(s2r_tid(1), s2r_tid(2), s2r_tid(3), *body, sts(3, 8), EXIT))
            (work / 'jobs.json').write_text(json.dumps([dict(
                key='k', stage='cs', code=str(work / 'k.bin'),
                tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], debug=True, shared=0x1000,
            )]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertTrue((work / 'k.spv').exists(), r.stdout + r.stderr)
            import dmsh_geometry
            dmsh_geometry.flatten_sets(work / 'k.spv')
            r = subprocess.run(
                [sc, '--msl', '--msl-version', dmsh_chain.MSL_VERSION, '--msl-argument-buffers', str(work / 'k.spv')],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            return r.stdout

    def test_fsetp_gt_zero_collapses_no_select_no_abs(self):
        out = self.msl(fsetp(1, RZ, GT, ftz=True), sel(3, 1, 2))
        self.assertIn(POS_FLT_MIN_STR, out)
        self.assertNotIn('? 0.0 :', out)
        self.assertNotIn('abs(', out)

    def test_fsetp_lt_zero_collapses_neg_flt_min(self):
        out = self.msl(fsetp(1, RZ, LT, ftz=True), sel(3, 1, 2))
        self.assertIn(NEG_FLT_MIN_STR, out)
        self.assertNotIn('? 0.0 :', out)
        self.assertNotIn('abs(', out)

    def test_fsetp_ge_le_eq_ne_zero_collapses(self):
        out_ge = self.msl(fsetp(1, RZ, GE, ftz=True), sel(3, 1, 2))
        self.assertIn(NEG_FLT_MIN_STR, out_ge)
        self.assertNotIn('? 0.0 :', out_ge)
        self.assertNotIn('abs(', out_ge)

        out_le = self.msl(fsetp(1, RZ, LE, ftz=True), sel(3, 1, 2))
        self.assertIn(POS_FLT_MIN_STR, out_le)
        self.assertNotIn('? 0.0 :', out_le)
        self.assertNotIn('abs(', out_le)

        out_eq = self.msl(fsetp(1, RZ, EQ, ftz=True), sel(3, 1, 2))
        self.assertIn(POS_FLT_MIN_STR, out_eq)
        self.assertIn('abs(', out_eq)
        self.assertNotIn('? 0.0 :', out_eq)

        out_ne = self.msl(fsetp(1, RZ, NE, ftz=True), sel(3, 1, 2))
        self.assertIn(POS_FLT_MIN_STR, out_ne)
        self.assertIn('abs(', out_ne)
        self.assertNotIn('? 0.0 :', out_ne)

    def test_duplicate_ftz_same_register_deduplicated(self):
        # Two comparisons on R1 vs R2 and R1 vs R3 in the same block:
        # without CSE: 4 flushes (R1, R2, R1, R3); with CSE: 3 flushes (R1 reused, R2, R3).
        out = self.msl(
            fsetp(1, 2, GT, ftz=True, p_dst=0, p_in=PT, bop=0),
            fsetp(1, 3, LT, ftz=True, p_dst=0, p_in=0, bop=1),
            sel(3, 1, 2, p_src=0),
        )
        self.assertEqual(out.count(POS_FLT_MIN_STR), 3, out)

    def test_fsetp_neu_self_preserves_isnan_and_dedups(self):
        out = self.msl(fsetp(1, 1, NEU, ftz=True), sel(3, 1, 2))
        self.assertIn('isnan(', out)
        # Duplicate FlushDenormal(R1) on both sides of FSETP.NEU.FTZ R1, R1 deduplicated from 2 to 1.
        self.assertEqual(out.count(POS_FLT_MIN_STR), 1, out)


if __name__ == '__main__':
    unittest.main()
