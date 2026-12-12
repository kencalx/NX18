#!/usr/bin/env python3
"""Wave 43 Track W43-1: Native Packed half2 (v2float16) Vector Shader ALU & HMMA Fallback tests.

Covers:
1. Ampere (sm86) packed half2 ALU codegen (HADD2, HMUL2, HFMA2, HFMA2.MMA):
   - Plain .F16_V2 emits native half2 ALU with 0 float2(as_type<half2>) unpacks and 0 half2(float2(...)) packs.
   - Reduced-precision emits bare half2 +, *, fma(half2, half2, half2).
   - Swizzles .H0_H0 and .H1_H1 use bitwise U32 lane broadcasts; .F32 source/dest stays on scalar FP32 fallback.
   - Source modifiers abs / neg / -|x|, HFMA2 .H0_NH1 lane-cross negate, .FTZ pre/post-flush (preserving -0.0h),
     .RELU (NaN-preserving), and .SAT (NaN/neg -> +0.0h, > 1.0h -> 1.0h).
   - Constant folding (HADD2 -RZ, imm; HFMA2 -RZ, RZ, imm) and non-commutative CSE (preserving NaN precedence).
2. Maxwell (sm53) packed half2 ALU codegen (Hadd2R/I/32i, Hmul2R/I/32i, Hfma2R/I/32i):
   - OFmt.F16 uses native half2 ALU; OFmt.MrgH0, OFmt.MrgH1, and OFmt.F32 stay on scalar fallback.
3. HMMA.16816.F16 software fallback (HelperFunctionManager.GenerateHmma16816F16):
   - Shares A-row and B-column shared-memory loads/unpacks (32 loads vs 64, 64 unpacks vs 128) while
     preserving Ampere's exact 8-product FP32 accumulation + midpoint FP16 round.
4. Live Apple Silicon Metal GPU execution parity & 64-FMA half2 vs scalar microbenchmark (macOS + xcrun).
"""
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain  # noqa: E402

# Ampere (sm86) SASS encoding helpers
A_EXIT = (0x000fea0003800000, 0x000000000000794d)
A_STORE_S = (0x000fe8000000c800, 0x0000080609008388)  # STS.U32 [R9 * 16 + 8], R6
A_ULDC_SB0 = (0x000fe20000000a00, 0x0000040000047ab9)  # ULDC.64 UR4, c[0][0x10]
A_MOV_R8_UR4 = (0x000fe20008000f00, 0x0000000400087c02)
A_MOV_R9_UR5 = (0x000fe20008000f00, 0x0000000500097c02)


def a_inst(hi, lo):
    return struct.pack('<QQ', lo, hi)


def a_wait(i):
    return (i[0] | (0x3f << 52), i[1])


def a_s2r_tid(rd, sr=0x21):
    return (0x000e260000000000 | ((sr & 0xff) << 8), 0x0000000000007919 | ((rd & 0xff) << 16))


def a_half_op(
    op9, rd, ra, rb=255, rc=255, *,
    form=1, swz_a=0, swz_32=0, swz_64=0,
    neg_a=False, abs_a=False, neg_32=False, abs_32=False, neg_64=False, abs_64=False,
    sat=False, f32=False, relu=False, ftz=False, h0_nh1=False, imm32=None,
):
    lo = (op9 & 0x1ff) | ((form & 7) << 9) | (7 << 12) | ((rd & 0xff) << 16) | ((ra & 0xff) << 24)
    if imm32 is not None:
        lo |= (imm32 & 0xffffffff) << 32
    else:
        lo |= ((rb & 0xff) << 32) | ((swz_32 & 3) << 60) | (int(abs_32) << 62) | (int(neg_32) << 63)
    hi = (
        0x000fe20000000000
        | (rc & 0xff)
        | (int(neg_a) << 8)
        | (int(abs_a) << 9)
        | ((swz_a & 3) << 10)
        | (int(sat) << 13)
        | (int(f32) << 14)
        | (int(relu) << 15)
        | (int(ftz) << 16)
        | ((swz_64 & 3) << 17)
        | (int(abs_64) << 19)
        | (int(neg_64) << 20)
        | (int(h0_nh1) << 22)
    )
    return (hi, lo)


def a_ldg(rd, ra, off):
    return (0x000fe2200c1e1900, ((off & 0xffffff) << 40) | (0x3f << 32) | ((ra & 0xff) << 24) | ((rd & 0xff) << 16) | 0x7981)


def a_stg(ra, rs, off):
    return (0x000fe2200c101900, ((off & 0xffffff) << 40) | ((rs & 0xff) << 32) | ((ra & 0xff) << 24) | (0xff << 16) | 0x7986)


def a_imad_wide_u32_imm(rd, ra, imm, rc):
    # IMAD.WIDE.U32 Rd, Ra, imm, Rc (form 4, op9=0x025, unsigned bit 73=0, Pd=PT 7<<17, !PT 0xf<<23)
    lo = 0x025 | (4 << 9) | (7 << 12) | ((rd & 0xff) << 16) | ((ra & 0xff) << 24) | ((imm & 0xffffffff) << 32)
    hi = 0x000fe20000000000 | (rc & 0xff) | (7 << 17) | (0xf << 23)
    return (hi, lo)


def a_hmma16816_f16(rd, ra, rb, rc):
    # HMMA.16816.F16 Rd, Ra, Rb, Rc (0x23c, size=1 via bit 75=1, bit 76=0 f16 accum)
    lo = 0x23c | (7 << 12) | ((rd & 0xff) << 16) | ((ra & 0xff) << 24) | ((rb & 0xff) << 32)
    hi = 0x000fe20000000800 | (rc & 0xff)
    return (hi, lo)


# Maxwell (sm53) SASS encoding helpers
M_SCHED = 0x001f8000fc0007e0
M_NOP = 0x50b0000000070f00
M_EXIT = 0xe30000000007000f


def m_pack(ops):
    out = bytearray()
    for i in range(0, len(ops), 3):
        grp = list(ops[i:i + 3])
        while len(grp) < 3:
            grp.append(M_NOP)
        out += struct.pack('<4Q', M_SCHED, *grp)
    return bytes(out)


def m_s2r(rd, sr=0x21):
    return (0xF0C8 << 48) | ((sr & 0xFF) << 20) | (7 << 16) | (rd & 0xFF)


def m_sts(ra, rs, off=0):
    return (0xEF5C << 48) | ((off & 0xFFFFFF) << 20) | (7 << 16) | ((ra & 0xFF) << 8) | (rs & 0xFF)


def m_hadd2_r(rd, ra, rb, *, sat=False, swz_a=0, swz_b=0, ofmt=0, neg_a=False, abs_a=False, neg_b=False, abs_b=False):
    return (
        (0xBA2 << 51) | ((ofmt & 3) << 49) | ((swz_a & 3) << 47)
        | (int(abs_a) << 44) | (int(neg_a) << 43) | (int(sat) << 32)
        | (int(neg_b) << 31) | (int(abs_b) << 30) | ((swz_b & 3) << 28)
        | ((rb & 0xFF) << 20) | (7 << 16) | ((ra & 0xFF) << 8) | (rd & 0xFF)
    )


def m_hmul2_r(rd, ra, rb, *, sat=False, swz_a=0, swz_b=0, ofmt=0, neg_a=False, abs_a=False, abs_b=False):
    return (
        (0xBA1 << 51) | ((ofmt & 3) << 49) | ((swz_a & 3) << 47)
        | (int(abs_a) << 44) | (int(sat) << 32)
        | (int(neg_a) << 31) | (int(abs_b) << 30) | ((swz_b & 3) << 28)
        | ((rb & 0xFF) << 20) | (7 << 16) | ((ra & 0xFF) << 8) | (rd & 0xFF)
    )


def m_hfma2_r(rd, ra, rb, rc, *, sat=False, swz_a=0, swz_b=0, swz_c=0, ofmt=0, neg_a=False, neg_c=False):
    return (
        (0xBA0 << 51) | ((ofmt & 3) << 49) | ((swz_a & 3) << 47)
        | ((rc & 0xFF) << 39) | ((swz_c & 3) << 35) | (int(sat) << 32)
        | (int(neg_a) << 31) | (int(neg_c) << 30) | ((swz_b & 3) << 28)
        | ((rb & 0xFF) << 20) | (7 << 16) | ((ra & 0xFF) << 8) | (rd & 0xFF)
    )


def _find_xlate():
    for env in ('DMSH_TEST_XLATE', 'XLATE'):
        p = os.environ.get(env)
        if p and os.path.exists(p):
            return p
    default = TOOLS / 'dmsh_xlate_bin' / 'dmsh_xlate'
    if default.exists() and sys.platform == 'darwin':
        return str(default)
    return None


def _find_spirv_cross():
    if sys.platform == 'darwin':
        p = TOOLS / 'spirv_cross_bin' / 'spirv-cross'
        if p.exists():
            return str(p)
    p = shutil.which('spirv-cross')
    if p:
        return p
    for cand in (r'C:\VulkanSDK\1.4.363.1\Bin\spirv-cross.exe',):
        if os.path.exists(cand):
            return cand
    return None


def _find_spirv_val():
    p = shutil.which('spirv-val')
    if p:
        return p
    for cand in (r'C:\VulkanSDK\1.4.363.1\Bin\spirv-val.exe', '/opt/homebrew/bin/spirv-val'):
        if os.path.exists(cand):
            return cand
    return None


def _pack_h2(lo, hi):
    return (lo & 0xffff) | ((hi & 0xffff) << 16)


def _h2f(h):
    return struct.unpack('<e', struct.pack('<H', h & 0xffff))[0]


def _f2h(f):
    if math.isnan(f):
        return 0x7e00
    try:
        return struct.unpack('<H', struct.pack('<e', f))[0]
    except OverflowError:
        return 0xfc00 if math.copysign(1.0, f) < 0 else 0x7c00


def _is_f16_nan(h):
    return (h & 0x7fff) > 0x7c00


def _f16_flush(h):
    return (h & 0x8000) if (h & 0x7c00) == 0 else h


def _f16_sat(h):
    if h > 0x7c00:
        return 0x0000
    return min(h, 0x3c00)


def _f16_relu(h):
    if 0x8000 <= h <= 0xfc00:
        return 0x0000
    return h


def _ref_half_op(kind, a_word, b_word, c_word=0, *, swz_a=0, swz_b=0, swz_c=0,
                 abs_a=False, neg_a=False, abs_b=False, neg_b=False, abs_c=False, neg_c=False,
                 ftz=False, sat=False, relu=False, h0_nh1=False):
    def prep(w, swz, ab, ng):
        lo, hi = w & 0xffff, (w >> 16) & 0xffff
        if swz == 2:
            hi = lo
        elif swz == 3:
            lo = hi
        out = []
        for h in (lo, hi):
            if ab:
                h &= 0x7fff
            if ng:
                h ^= 0x8000
            if ftz:
                h = _f16_flush(h)
            out.append(h)
        return out

    al = prep(a_word, swz_a, abs_a, neg_a)
    bl = prep(b_word, swz_b, abs_b, neg_b)
    cl = prep(c_word, swz_c, abs_c, neg_c)
    if h0_nh1:
        bl = [bl[1] ^ 0x8000, bl[0]]

    res_lanes = []
    for i in range(2):
        ha, hb, hc = al[i], bl[i], cl[i]
        if _is_f16_nan(ha) or _is_f16_nan(hb) or (kind == 'fma' and _is_f16_nan(hc)):
            rh = 0x7e00
        else:
            fa, fb, fc = _h2f(ha), _h2f(hb), _h2f(hc)
            if kind == 'add':
                val = fa + fb
            elif kind == 'mul':
                val = fa * fb
            else:
                try:
                    val = math.fma(fa, fb, fc) if hasattr(math, 'fma') else (fa * fb + fc)
                except ValueError:
                    val = math.nan
            rh = _f2h(val)
        if sat:
            rh = _f16_sat(rh)
        elif relu:
            rh = _f16_relu(rh)
        if ftz:
            rh = _f16_flush(rh)
        res_lanes.append(rh)
    return _pack_h2(res_lanes[0], res_lanes[1])


def _h2_matches(got, expected):
    for shift in (0, 16):
        g = (got >> shift) & 0xffff
        e = (expected >> shift) & 0xffff
        if _is_f16_nan(e):
            if not _is_f16_nan(g):
                return False
        elif g != e:
            return False
    return True


class _Half2Base(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.xlate = _find_xlate()
        cls.spirv_cross = _find_spirv_cross()
        cls.spirv_val = _find_spirv_val()
        if not cls.xlate or not cls.spirv_cross:
            raise unittest.SkipTest('needs dmsh_xlate and spirv-cross')

    def translate_code(self, code, *, arch='sm86', shared=0x1000, reduced=False, nvn2_cs=None, local=None):
        with tempfile.TemporaryDirectory(prefix='w43_h2_') as td:
            w = Path(td)
            (w / 'k.bin').write_bytes(code)
            job = {'key': 'k', 'stage': 'cs', 'arch': arch, 'code': str(w / 'k.bin'), 'shared': shared, 'reduced': reduced}
            if nvn2_cs is not None:
                job['nvn2_cs'] = nvn2_cs
            if local is not None:
                job['local'] = local
            (w / 'j.json').write_text(json.dumps([job]))
            rx = subprocess.run([self.xlate, str(w / 'j.json'), str(w)], capture_output=True, text=True)
            self.assertEqual(rx.returncode, 0, rx.stderr or rx.stdout)
            spv = w / 'k.spv'
            self.assertTrue(spv.exists(), rx.stderr or rx.stdout)
            if self.spirv_val:
                rv = subprocess.run([self.spirv_val, '--target-env', 'vulkan1.2', str(spv)], capture_output=True, text=True)
                self.assertEqual(rv.returncode, 0, f'spirv-val failed:\n{rv.stderr}')
            rc = subprocess.run([self.spirv_cross, *dmsh_chain.CROSS_MSL, str(spv)], capture_output=True, text=True)
            self.assertEqual(rc.returncode, 0, f'spirv-cross failed:\n{rc.stderr}')
            return rc.stdout

    def kept_sm86(self, *ops, srcs=(19, 20, 21), reduced=False):
        pre = b''.join(a_inst(*a_s2r_tid(r)) for r in (9, *srcs))
        body = b''.join(a_inst(*a_wait(i)) for i in ops)
        return self.translate_code(pre + body + a_inst(*a_wait(A_STORE_S)) + a_inst(*A_EXIT), arch='sm86', reduced=reduced)

    def kept_sm53(self, *ops, srcs=(1, 2, 3), reduced=False):
        seq = [m_s2r(0, 0x21)] + [m_s2r(r, 0x21) for r in srcs] + list(ops) + [m_sts(0, 10, 0), M_EXIT]
        return self.translate_code(m_pack(seq), arch='sm53', reduced=reduced)


class TestAmpereHalf2Codegen(_Half2Base):
    def test_plain_hadd2_hmul2_hfma2_emit_native_half2_zero_unpack_pack(self):
        cases = (
            ('hadd2', a_half_op(0x030, 6, 19, 20), 'spvFAdd(as_type<half2>(', ' + as_type<half2>('),
            ('hmul2', a_half_op(0x032, 6, 19, 20), 'spvFMul(as_type<half2>(', ' * as_type<half2>('),
            ('hfma2', a_half_op(0x031, 6, 19, 20, 21), 'fma(as_type<half2>(', 'fma(as_type<half2>('),
            ('hfma2_mma', a_half_op(0x035, 6, 19, 20, 21), 'fma(as_type<half2>(', 'fma(as_type<half2>('),
        )
        for name, op, strict_tok, reduced_tok in cases:
            for reduced, tok in ((False, strict_tok), (True, reduced_tok)):
                with self.subTest(op=name, reduced=reduced):
                    msl = self.kept_sm86(op, reduced=reduced)
                    self.assertIn(tok, msl)
                    self.assertNotIn('float2(as_type<half2>', msl)
                    self.assertNotIn('half2(float2(', msl)

    def test_swizzles_and_abs_neg_modifiers(self):
        msl_h0 = self.kept_sm86(a_half_op(0x030, 6, 19, 20, swz_a=2, abs_a=True, neg_32=True), reduced=True)
        self.assertNotIn('float2(as_type<half2>', msl_h0)
        self.assertIn('& 65535', msl_h0)
        self.assertIn('2147450879', msl_h0)     # 0x7fff7fff abs mask
        self.assertIn('-2147450880', msl_h0)    # 0x80008000 neg xor

        msl_h1 = self.kept_sm86(a_half_op(0x032, 6, 19, 20, swz_a=3, abs_a=True, neg_a=True), reduced=True)
        self.assertNotIn('float2(as_type<half2>', msl_h1)
        self.assertIn('>> uint(16)', msl_h1)
        self.assertIn('| (-2147450880)', msl_h1)  # -|x| sets both sign bits

    def test_hfma2_h0_nh1_rotates_and_negates_low_lane(self):
        msl = self.kept_sm86(a_half_op(0x031, 6, 19, 20, 21, h0_nh1=True), reduced=True)
        self.assertIn('fma(as_type<half2>(', msl)
        self.assertIn('^ 32768', msl)           # low-lane sign flip after 16-bit rotate
        self.assertNotIn('float2(as_type<half2>', msl)

    def test_ftz_relu_sat_modifiers_and_f32_fallback(self):
        msl_ftz = self.kept_sm86(a_half_op(0x032, 6, 19, 20, ftz=True), reduced=True)
        self.assertIn('31744', msl_ftz)         # 0x7c00 exponent test
        self.assertIn('2080374784', msl_ftz)    # 0x7c000000 exponent test
        self.assertNotIn('float2(as_type<half2>', msl_ftz)

        msl_relu = self.kept_sm86(a_half_op(0x031, 6, 19, 20, 21, relu=True), reduced=True)
        self.assertIn('fma(as_type<half2>(', msl_relu)
        self.assertIn('2080440319u', msl_relu)  # 0x7c00ffff NaN-preserving high-lane RELU bound

        msl_sat = self.kept_sm86(a_half_op(0x030, 6, 19, 20, sat=True), reduced=True)
        self.assertIn('15360u', msl_sat)        # 0x3c00 = 1.0h clamp
        self.assertIn('31744u', msl_sat)        # 0x7c00 = +Inf bound (NaN/neg -> 0)
        self.assertNotIn('float2(as_type<half2>', msl_sat)

        # .F32 dest and .F32 source must fall back to scalar FP32
        msl_f32_dst = self.kept_sm86(a_half_op(0x031, 6, 19, 20, 21, f32=True), reduced=True)
        self.assertIn('float2(as_type<half2>', msl_f32_dst)
        self.assertNotIn('fma(as_type<half2>(', msl_f32_dst)

        msl_f32_src = self.kept_sm86(a_half_op(0x030, 6, 19, 20, swz_32=1), reduced=True)
        self.assertIn('float2(as_type<half2>', msl_f32_src)

    def test_constant_folding_and_non_commutative_cse(self):
        # HADD2 R6, -RZ, (1.5h, 2.0h) -> folds to 0x40003e00 (1073757696u)
        fold_add = a_half_op(0x030, 6, 255, form=2, neg_a=True, imm32=0x40003e00)
        msl_add = self.kept_sm86(fold_add, srcs=(), reduced=True)
        self.assertIn('1073757696u', msl_add)
        self.assertNotIn('half2', msl_add)

        # HFMA2.MMA R6, -RZ, RZ, (1.0h, -0.5h) -> folds to 0xb8003c00 (3087023104u)
        fold_fma = a_half_op(0x035, 6, 255, 255, 255, form=2, neg_a=True, imm32=0xb8003c00)
        msl_fma = self.kept_sm86(fold_fma, srcs=(), reduced=True)
        self.assertIn('3087023104u', msl_fma)
        self.assertNotIn('half2', msl_fma)

        # Duplicate Half2Add(R19, R20) CSEs to 1 add; swapped Half2Add(R20, R19) stays distinct (NaN precedence)
        pre_xy = a_inst(*a_s2r_tid(9, 0x21)) + a_inst(*a_s2r_tid(19, 0x21)) + a_inst(*a_s2r_tid(20, 0x22))
        dup_code = pre_xy + b''.join(a_inst(*a_wait(i)) for i in (
            a_half_op(0x030, 7, 19, 20),
            a_half_op(0x030, 8, 19, 20),
            a_half_op(0x032, 6, 7, 8),
        )) + a_inst(*a_wait(A_STORE_S)) + a_inst(*A_EXIT)
        msl_dup = self.translate_code(dup_code, arch='sm86', reduced=True)
        self.assertEqual(len(re.findall(r'\+\s*as_type<half2>', msl_dup)), 1, msl_dup)

        swp_code = pre_xy + b''.join(a_inst(*a_wait(i)) for i in (
            a_half_op(0x030, 7, 19, 20),
            a_half_op(0x030, 8, 20, 19),
            a_half_op(0x032, 6, 7, 8),
        )) + a_inst(*a_wait(A_STORE_S)) + a_inst(*A_EXIT)
        msl_swp = self.translate_code(swp_code, arch='sm86', reduced=True)
        self.assertEqual(len(re.findall(r'\+\s*as_type<half2>', msl_swp)), 2, msl_swp)


class TestMaxwellHalf2Codegen(_Half2Base):
    def test_ofmt_f16_uses_native_half2_and_merge_or_f32_falls_back(self):
        msl_add = self.kept_sm53(m_hadd2_r(10, 1, 2, swz_a=2, swz_b=3, sat=True), reduced=True)
        self.assertNotIn('float2(as_type<half2>', msl_add)
        self.assertIn('15360u', msl_add)

        msl_mul = self.kept_sm53(m_hmul2_r(10, 1, 2, neg_a=True, abs_b=True), reduced=True)
        self.assertNotIn('float2(as_type<half2>', msl_mul)
        self.assertIn('as_type<half2>', msl_mul)

        msl_fma = self.kept_sm53(m_hfma2_r(10, 1, 2, 3, neg_c=True), reduced=True)
        self.assertIn('fma(as_type<half2>(', msl_fma)
        self.assertNotIn('float2(as_type<half2>', msl_fma)

        # OFmt.MrgH0 (2) and OFmt.F32 (1) stay on scalar path
        msl_mrg = self.kept_sm53(m_hadd2_r(10, 1, 2, ofmt=2), srcs=(1, 2, 10), reduced=True)
        self.assertIn('half2(float2(', msl_mrg)

        msl_f32 = self.kept_sm53(m_hfma2_r(10, 1, 2, 3, ofmt=1), reduced=True)
        self.assertNotIn('fma(as_type<half2>(', msl_f32)


class TestHmmaFallbackCodegen(_Half2Base):
    def test_hmma16816_f16_shares_loads_and_midpoint_packs(self):
        code = (
            b''.join(a_inst(*a_s2r_tid(r)) for r in (4, 5, 6, 7, 8, 9, 10, 11))
            + a_inst(*a_wait(a_hmma16816_f16(6, 4, 8, 10)))
            + a_inst(*a_wait(A_STORE_S))
            + a_inst(*A_EXIT)
        )
        msl = self.translate_code(code, arch='sm86', shared=0x1000, reduced=True, local=[32, 1, 1])
        self.assertIn('dmsh_hmma16816_f16', msl)
        fn_start = msl.index('dmsh_hmma16816_f16(')
        fn_end = msl.index('kernel void main0')
        body = msl[fn_start:fn_end]
        # 8 k-words * (2 A rows + 2 B cols) * 2 lanes = 64 k-unpacks (down from 128) + 4 C + 4 mid-K = 72
        self.assertEqual(len(re.findall(r'float2\(as_type<half2>', body)), 64 + 4 + 4)
        # 2 mid-K packs (kw==3, one per row) + 2 final packs (d[0], d[1]) = 4 (down from 6)
        self.assertEqual(len(re.findall(r'half2\(float2\(', body)), 4)


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs Metal on macOS')
class TestMetalGpuHalf2ParityAndBench(_Half2Base):
    RUNNER_M = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mach/mach_time.h>

static double mach_ms(uint64_t dt) {
    static mach_timebase_info_data_t tb = {0, 0};
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (double)dt * (double)tb.numer / (double)tb.denom / 1e6;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 5) { fprintf(stderr, "usage: runner metallib io.bin threads iters\n"); return 2; }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "no Metal device\n"); return 2; }
        NSError *err = nil;
        NSData *libData = [NSData dataWithContentsOfFile:@(argv[1])];
        id<MTLLibrary> lib = [dev newLibraryWithData:dispatch_data_create(libData.bytes, libData.length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&err];
        if (!lib) { fprintf(stderr, "lib: %s\n", err.description.UTF8String); return 1; }
        id<MTLFunction> fn = [lib newFunctionWithName:@"main0"];
        if (!fn) { fprintf(stderr, "no main0\n"); return 1; }
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
        if (!pso) { fprintf(stderr, "pso: %s\n", err.description.UTF8String); return 1; }

        NSData *inData = [NSData dataWithContentsOfFile:@(argv[2])];
        int threads = atoi(argv[3]);
        int iters = atoi(argv[4]);
        id<MTLBuffer> storage = [dev newBufferWithBytes:inData.bytes length:inData.length options:MTLResourceStorageModeShared];
        id<MTLArgumentEncoder> encArg = [fn newArgumentEncoderWithBufferIndex:0];
        id<MTLBuffer> argBuf = [dev newBufferWithLength:encArg.encodedLength options:MTLResourceStorageModeShared];
        [encArg setArgumentBuffer:argBuf offset:0];
        [encArg setBuffer:storage offset:0 atIndex:0];

        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSUInteger tg = 256;
        if ((NSUInteger)threads < tg) tg = (NSUInteger)threads;
        MTLSize grid = MTLSizeMake((NSUInteger)threads, 1, 1);
        MTLSize tgs = MTLSizeMake(tg, 1, 1);

        // Warmup
        {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce useResource:storage usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            [ce setBuffer:argBuf offset:0 atIndex:0];
            [ce dispatchThreads:grid threadsPerThreadgroup:tgs];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.status != MTLCommandBufferStatusCompleted) { fprintf(stderr, "gpu err: %s\n", cb.error.description.UTF8String); return 1; }
        }

        if (iters > 1) {
            for (int i = 0; i < iters; i++) {
                uint64_t t0 = mach_absolute_time();
                id<MTLCommandBuffer> cb = [q commandBuffer];
                id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:pso];
                [ce useResource:storage usage:MTLResourceUsageRead | MTLResourceUsageWrite];
                [ce setBuffer:argBuf offset:0 atIndex:0];
                [ce dispatchThreads:grid threadsPerThreadgroup:tgs];
                [ce endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                uint64_t t1 = mach_absolute_time();
                printf("%.4f\n", mach_ms(t1 - t0));
            }
        }
        [[NSData dataWithBytes:storage.contents length:inData.length] writeToFile:@(argv[2]) atomically:YES];
        return 0;
    }
}
'''

    @classmethod
    def setUpClass(cls):
        super().setUpClass()
        cls._td = tempfile.TemporaryDirectory(prefix='w43_mtl_')
        cls._w = Path(cls._td.name)
        (cls._w / 'runner.m').write_text(cls.RUNNER_M)
        subprocess.run(
            ['clang', '-O2', '-fobjc-arc', '-framework', 'Metal', '-framework', 'Foundation',
             str(cls._w / 'runner.m'), '-o', str(cls._w / 'runner')],
            check=True, capture_output=True, text=True,
        )

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, '_td'):
            cls._td.cleanup()

    def _compile_and_run_msl(self, name, msl, words, threads, iters=1):
        m_path = self._w / f'{name}.metal'
        air_path = self._w / f'{name}.air'
        lib_path = self._w / f'{name}.metallib'
        io_path = self._w / f'{name}.bin'
        m_path.write_text(msl)
        metal_cmd = ['xcrun', '-sdk', 'macosx', 'metal', '-c', dmsh_chain.MAC_MIN_FLAG, '-std=metal3.2', str(m_path), '-o', str(air_path)]
        r = subprocess.run(metal_cmd, capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, f'metal compile failed for {name}:\n{r.stderr}')
        subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air_path), '-o', str(lib_path)], check=True, capture_output=True)
        io_path.write_bytes(struct.pack(f'<{len(words)}I', *words))
        rr = subprocess.run([str(self._w / 'runner'), str(lib_path), str(io_path), str(threads), str(iters)], capture_output=True, text=True)
        self.assertEqual(rr.returncode, 0, f'runner failed for {name}:\n{rr.stderr}')
        out_bytes = io_path.read_bytes()
        out_words = list(struct.unpack(f'<{len(words)}I', out_bytes))
        times = [float(ln) for ln in rr.stdout.splitlines() if ln.strip()]
        return out_words, times

    def _build_sm86_storage_kernel(self, body_ops):
        # Each thread processes row = tid (4 words: a, b, c, out) in cp_s0
        prog = [
            A_ULDC_SB0,
            A_MOV_R8_UR4,
            A_MOV_R9_UR5,
            a_s2r_tid(10),
            a_imad_wide_u32_imm(8, 10, 16, 8),
            a_ldg(1, 8, 0),
            a_ldg(2, 8, 4),
            a_ldg(3, 8, 8),
            *body_ops,
            a_stg(8, 6, 12),
        ]
        return b''.join(a_inst(*a_wait(i)) for i in prog) + a_inst(*A_EXIT)

    def test_gpu_bit_exact_parity_all_modes(self):
        rows = [
            (_pack_h2(0x3c00, 0x4000), _pack_h2(0x3800, 0xbc00), _pack_h2(0x3c00, 0x3c00)),  # normal
            (_pack_h2(0x0000, 0x8000), _pack_h2(0x8000, 0x0000), _pack_h2(0x0000, 0x8000)),  # +/-0.0h
            (_pack_h2(0x0001, 0x8001), _pack_h2(0x3c00, 0x3c00), _pack_h2(0x0000, 0x0000)),  # +/-min_subnorm
            (_pack_h2(0x03ff, 0x83ff), _pack_h2(0x3800, 0x3800), _pack_h2(0x0000, 0x8000)),  # max_subnorm
            (_pack_h2(0x0400, 0x8400), _pack_h2(0x3800, 0x3800), _pack_h2(0x0000, 0x0000)),  # underflow to subnorm
            (_pack_h2(0x7bff, 0xfbff), _pack_h2(0x4000, 0x4000), _pack_h2(0x3c00, 0xbc00)),  # overflow
            (_pack_h2(0x7c00, 0xfc00), _pack_h2(0x0000, 0x3c00), _pack_h2(0x3c00, 0x3c00)),  # +/-Inf, 0*Inf
            (_pack_h2(0x7e00, 0x3c00), _pack_h2(0x3c00, 0xfe00), _pack_h2(0x3c00, 0x3c00)),  # +/-qNaN
            (_pack_h2(0x7c01, 0xfc01), _pack_h2(0x3c00, 0x3c00), _pack_h2(0x0000, 0x0000)),  # +/-sNaN
            (_pack_h2(0xea20, 0xea20), _pack_h2(0xc810, 0xc810), _pack_h2(0x0816, 0x0816)),  # PR #1902 single-round trap
            (_pack_h2(0x3c01, 0x3dff), _pack_h2(0x3c01, 0x3dff), _pack_h2(0x0001, 0x0001)),  # single-round trap 2
            (_pack_h2(0xbc00, 0x4200), _pack_h2(0x3c00, 0x3800), _pack_h2(0x0000, 0xbc00)),  # neg & >1.0h for SAT/RELU
        ]
        # Pad to 32 threads (1 warp)
        while len(rows) < 32:
            rows.append(rows[len(rows) % 12])

        specs = [
            ('hadd2_plain', 'add', a_half_op(0x030, 6, 1, 2), {}),
            ('hadd2_swz_mod', 'add', a_half_op(0x030, 6, 1, 2, swz_a=2, swz_32=3, abs_a=True, neg_32=True),
             dict(swz_a=2, swz_b=3, abs_a=True, neg_b=True)),
            ('hadd2_ftz', 'add', a_half_op(0x030, 6, 1, 2, ftz=True), dict(ftz=True)),
            ('hadd2_sat', 'add', a_half_op(0x030, 6, 1, 2, sat=True), dict(sat=True)),
            ('hmul2_plain', 'mul', a_half_op(0x032, 6, 1, 2), {}),
            ('hmul2_ftz', 'mul', a_half_op(0x032, 6, 1, 2, ftz=True), dict(ftz=True)),
            ('hmul2_sat', 'mul', a_half_op(0x032, 6, 1, 2, sat=True), dict(sat=True)),
            ('hmul2_relu', 'mul', a_half_op(0x032, 6, 1, 2, relu=True), dict(relu=True)),
            ('hfma2_plain', 'fma', a_half_op(0x031, 6, 1, 2, 3), {}),
            ('hfma2_ftz', 'fma', a_half_op(0x031, 6, 1, 2, 3, ftz=True), dict(ftz=True)),
            ('hfma2_sat', 'fma', a_half_op(0x031, 6, 1, 2, 3, sat=True), dict(sat=True)),
            ('hfma2_relu', 'fma', a_half_op(0x031, 6, 1, 2, 3, relu=True), dict(relu=True)),
            ('hfma2_nh1', 'fma', a_half_op(0x031, 6, 1, 2, 3, h0_nh1=True), dict(h0_nh1=True)),
        ]
        for name, kind, op, kw in specs:
            with self.subTest(case=name):
                code = self._build_sm86_storage_kernel([op])
                msl = self.translate_code(code, arch='sm86', nvn2_cs=[0, 1, 0, 0x20, 0], local=[32, 1, 1], reduced=True)
                self.assertNotIn('float2(as_type<half2>', msl)
                words = []
                for a, b, c in rows:
                    words.extend([a, b, c, 0])
                out_words, _ = self._compile_and_run_msl(name, msl, words, len(rows), iters=1)
                for idx, (a, b, c) in enumerate(rows[:12]):
                    got = out_words[idx * 4 + 3]
                    exp = _ref_half_op(kind, a, b, c, **kw)
                    self.assertTrue(
                        _h2_matches(got, exp),
                        f'{name} row {idx} (a=0x{a:08x}, b=0x{b:08x}, c=0x{c:08x}): got 0x{got:08x}, exp 0x{exp:08x}',
                    )

    def test_gpu_microbench_64fma_half2_vs_scalar(self):
        # 64 chained Ampere HFMA2 instructions (R6 = fma(R6, R2, R1) x 64) translated via W43-1 native half2
        body_ops = [a_half_op(0x031, 6, 3, 2, 1)] + [a_half_op(0x031, 6, 6, 2, 1) for _ in range(63)]
        code = self._build_sm86_storage_kernel(body_ops)
        msl_half2 = self.translate_code(code, arch='sm86', nvn2_cs=[0, 1, 0, 0x20, 0], local=[256, 1, 1], reduced=True)
        # Replace gl_LocalInvocationID.x with gl_GlobalInvocationID.x and wrap the 64-FMA body in an ALU-bound
        # 64-trip loop (4096 HFMA2s = 8192 FP16 FMAs per thread) to measure true GPU ALU throughput, not dispatch overhead.
        msl_h2_single = msl_half2.replace(
            'uint3 gl_LocalInvocationID [[thread_position_in_threadgroup]]',
            'uint3 gl_LocalInvocationID [[thread_position_in_grid]]',
        )
        self.assertEqual(len(re.findall(r'float2\(as_type<half2>', msl_h2_single)), 0)
        self.assertEqual(len(re.findall(r'half2\(float2\(', msl_h2_single)), 0)
        self.assertGreaterEqual(len(re.findall(r'fma\(', msl_h2_single)), 64)

        # Build ALU-bound 64x64 FMA kernels comparing native packed half2 vs pre-W43 scalar unpack->fma(half)->pack
        h2_steps = '\n'.join('        acc = as_type<uint>(fma(as_type<half2>(acc), as_type<half2>(b), as_type<half2>(a)));' for _ in range(64))
        scalar_steps = '\n'.join(
            '        {\n'
            '            float2 _sa = float2(as_type<half2>(a));\n'
            '            float2 _sb = float2(as_type<half2>(b));\n'
            '            float2 _sc = float2(as_type<half2>(acc));\n'
            '            float _lo = float(fma(half(_sc.x), half(_sb.x), half(_sa.x)));\n'
            '            float _hi = float(fma(half(_sc.y), half(_sb.y), half(_sa.y)));\n'
            '            acc = as_type<uint>(half2(float2(_lo, _hi)));\n'
            '        }'
            for _ in range(64)
        )
        hdr = (
            '#include <metal_stdlib>\nusing namespace metal;\n'
            'struct _S { uint _m0[1]; };\n'
            'struct spvDescriptorSetBuffer0 { device _S* cp_s0 [[id(0)]]; };\n'
            'kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], '
            'uint3 gid [[thread_position_in_grid]]) {\n'
            '    uint idx = gid.x * 4u;\n'
            '    uint a = (*spvDescriptorSet0.cp_s0)._m0[idx + 0u];\n'
            '    uint b = (*spvDescriptorSet0.cp_s0)._m0[idx + 1u];\n'
            '    uint acc = (*spvDescriptorSet0.cp_s0)._m0[idx + 2u];\n'
            '    for (uint rep = 0u; rep < 64u; rep++) {\n'
        )
        ftr = (
            '    }\n'
            '    (*spvDescriptorSet0.cp_s0)._m0[idx + 3u] = acc;\n'
            '}\n'
        )
        msl_h2_bench = hdr + h2_steps + '\n' + ftr
        msl_scalar_bench = hdr + scalar_steps + '\n' + ftr

        # First verify bit-exact parity of the translated 64-FMA kernel itself on 4096 threads
        words_small = [0x2c002800, 0x3bf03be0, 0x38003400, 0] * 4096
        out_xlate, _ = self._compile_and_run_msl('verify_64fma_xlate', msl_h2_single, words_small, 4096, iters=1)
        exp_64 = 0x38003400
        for _ in range(64):
            exp_64 = _ref_half_op('fma', exp_64, 0x3bf03be0, 0x2c002800)
        self.assertEqual(out_xlate[3], exp_64, f'translated 64-FMA mismatch: got 0x{out_xlate[3]:08x}, exp 0x{exp_64:08x}')

        threads = 262144
        words = [0x2c002800, 0x3bf03be0, 0x38003400, 0] * threads
        out_h2, t_h2 = self._compile_and_run_msl('bench_64fma_half2', msl_h2_bench, words, threads, iters=15)
        out_sc, t_sc = self._compile_and_run_msl('bench_64fma_scalar', msl_scalar_bench, words, threads, iters=15)

        # Bit-exact parity between native half2 and scalar reference across all 262,144 threads
        self.assertEqual(out_h2[3::4], out_sc[3::4])
        med_h2 = statistics.median(t_h2)
        med_sc = statistics.median(t_sc)
        speedup = med_sc / max(med_h2, 1e-6)
        print(
            f'\n[W43-1 M4 Max 64x64-FMA Bench] threads={threads} iters=15 '
            f'half2_median={med_h2:.4f}ms scalar_median={med_sc:.4f}ms speedup={speedup:.2f}x '
            f'xlate_64fma_msl_lines={len(msl_h2_single.splitlines())} scalar_64fma_msl_lines={len(msl_scalar_bench.splitlines())}',
            flush=True,
        )


if __name__ == '__main__':
    unittest.main()
