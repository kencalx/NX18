#!/usr/bin/env python3
"""Wave 11 regression and invariant unit tests for dmsh_rewrite.py.

Covers _hoist_cbsize / select_guards (B023 closure-binding regression, multi-function
hoisting, idempotence, collision avoidance, fail-closed unbalanced braces), bit0_mask,
precise, mul_extended, nocontraction_inline, float_add_msl, hmma_msl / hmma_bslots,
border_emu, discard_outputs / discard_unify, frag_z_snap, ldsm_barriers, and shared_store_msl.
"""
import sys
import unittest
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
if str(TOOLS) not in sys.path:
    sys.path.insert(0, str(TOOLS))

import dmsh_abi as abi
import dmsh_rewrite

C25 = f'vp_c{abi.CBSIZE_BANK}'


class TestHoistCbsizeAndSelectGuards(unittest.TestCase):
    def _sample_msl(self):
        return (
            '#include <metal_stdlib>\n'
            'using namespace metal;\n\n'
            'static inline float helper(constant spvDescriptorSetBuffer0& spvDescriptorSet0, uint idx)\n'
            '{\n'
            f'    bool _1 = idx < ((*spvDescriptorSet0.{C25})._m0[0].x >> 2u);\n'
            '    float _2 = _1 ? (*spvDescriptorSet0.vp_c3)._m0[_1 ? idx : 0].x : 0.0;\n'
            f'    bool _3 = (idx + 1u) < ((*spvDescriptorSet0.{C25})._m0[0].x >> 2u);\n'
            '    float _4 = _3 ? (*spvDescriptorSet0.vp_c3)._m0[_3 ? (idx + 1u) : 0].y : 0.0;\n'
            f'    bool _5 = idx < ((*spvDescriptorSet0.{C25})._m0[1].w >> 4u);\n'
            '    float _6 = _5 ? (*spvDescriptorSet0.vp_c4)._m0[_5 ? idx : 0].x : 0.0;\n'
            '    return _2 + _4 + _6;\n'
            '}\n\n'
            'vertex void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint idx [[vertex_id]])\n'
            '{\n'
            '    if (idx > 0u)\n'
            '    {\n'
            f'        bool _10 = idx < ((*spvDescriptorSet0.{C25})._m0[2].z >> 2u);\n'
            '        float _11 = _10 ? (*spvDescriptorSet0.vp_c5)._m0[_10 ? idx : 0].x : 0.0;\n'
            f'        bool _12 = (idx + 2u) < ((*spvDescriptorSet0.{C25})._m0[2].z >> 2u);\n'
            '        float _13 = _12 ? (*spvDescriptorSet0.vp_c5)._m0[_12 ? (idx + 2u) : 0].y : 0.0;\n'
            '        (void)(_11 + _13);\n'
            '    }\n'
            '}\n'
        )

    def test_select_guards_and_multi_function_hoist(self):
        src = self._sample_msl()
        out = dmsh_rewrite.select_guards(src)
        self.assertIn('select(0.0, (*spvDescriptorSet0.vp_c3)._m0[_1 ? idx : 0].x, _1)', out)
        self.assertIn('select(0.0, (*spvDescriptorSet0.vp_c5)._m0[_12 ? (idx + 2u) : 0].y, _12)', out)
        # Repeated loads hoisted per function; single-use load (_m0[1].w >> 4u) NOT hoisted
        self.assertIn(f'    const uint dm_sz_0 = ((*spvDescriptorSet0.{C25})._m0[0].x >> 2u);\n', out)
        self.assertIn(f'    const uint dm_sz_0 = ((*spvDescriptorSet0.{C25})._m0[2].z >> 2u);\n', out)
        self.assertNotIn(f'dm_sz_1 = ((*spvDescriptorSet0.{C25})._m0[1].w >> 4u)', out)
        self.assertEqual(out.count(f'((*spvDescriptorSet0.{C25})._m0[0].x >> 2u)'), 1)
        self.assertEqual(out.count(f'((*spvDescriptorSet0.{C25})._m0[2].z >> 2u)'), 1)
        # Idempotent on second application
        self.assertEqual(dmsh_rewrite.select_guards(out), out)

    def test_hoist_avoids_existing_dm_sz_name_collision(self):
        src = (
            'fragment void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint idx)\n'
            '{\n'
            '    uint dm_sz_0 = 99u;\n'
            f'    bool _1 = idx < ((*spvDescriptorSet0.fp_c{abi.CBSIZE_BANK})._m0[0].x >> 2u);\n'
            f'    bool _2 = (idx + 1u) < ((*spvDescriptorSet0.fp_c{abi.CBSIZE_BANK})._m0[0].x >> 2u);\n'
            '    (void)(dm_sz_0 + uint(_1) + uint(_2));\n'
            '}\n'
        )
        out = dmsh_rewrite._hoist_cbsize(src)
        self.assertIn(f'    const uint dm_sz_1 = ((*spvDescriptorSet0.fp_c{abi.CBSIZE_BANK})._m0[0].x >> 2u);\n', out)
        self.assertIn('idx < dm_sz_1;', out)
        self.assertIn('(idx + 1u) < dm_sz_1;', out)

    def test_hoist_unbalanced_braces_fails_closed(self):
        src = (
            'kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])\n'
            '{\n'
            f'    uint a = ((*spvDescriptorSet0.cp_c{abi.CBSIZE_BANK})._m0[0].x >> 2u);\n'
            f'    uint b = ((*spvDescriptorSet0.cp_c{abi.CBSIZE_BANK})._m0[0].x >> 2u);\n'
        )
        self.assertIs(dmsh_rewrite._hoist_cbsize(src), src)

    def test_select_guards_raises_on_unrewritten_bounded_read(self):
        src = (
            'vertex void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint idx)\n'
            '{\n'
            f'    bool _1 = idx < ((*spvDescriptorSet0.{C25})._m0[0].x >> 2u);\n'
            '    float _2 = _1 ? 1.0 : 0.0;\n'
            '}\n'
        )
        with self.assertRaises(ValueError):
            dmsh_rewrite.select_guards(src)


class TestFastPathsAndPrecisionRewrites(unittest.TestCase):
    def test_precise_rewrites_and_fast_path(self):
        plain = 'float x = a + b;\n'
        self.assertIs(dmsh_rewrite.precise(plain), plain)
        src = 'float a = fast::min(x, y); float b = fast::max(a, z); float c = fast::clamp(b, 0.0, 1.0);'
        out = dmsh_rewrite.precise(src)
        self.assertEqual(
            out,
            'float a = precise::min(x, y); float b = precise::max(a, z); float c = precise::clamp(b, 0.0, 1.0);',
        )

    def test_border_emu_fast_path_without_samples(self):
        src = 'using namespace metal;\nstruct spvDescriptorSetBuffer0 { sampler s [[id(0)]]; };\nkernel void main0() {}\n'
        self.assertIs(dmsh_rewrite.border_emu(src), src)

    def test_bit0_mask_precedence_and_signedness(self):
        src = (
            'fragment void main0()\n'
            '{\n'
            '    uint _1 = x & 1u;\n'
            '    bool _2 = _1 != 0u;\n'
            '    int _3 = _2 ? (-1) : 0;\n'
            '    int _4 = a | b & 1;\n'
            '    bool _5 = _4 != 0;\n'
            '    int _6 = _5 ? (-1) : 0;\n'
            '}\n'
        )
        out = dmsh_rewrite.bit0_mask(src)
        self.assertIn('int _3 = -int(_1);   // bit 0 as a mask (bit0_mask)', out)
        # Operator `|` binds looser than `&`, so `_4 = a | b & 1` is NOT bit 0 and must stay unchanged
        self.assertIn('int _6 = _5 ? (-1) : 0;', out)

    def test_mul_extended_scalar_overloads_and_idempotence(self):
        src = (
            'using namespace metal;\n'
            'template<typename T, typename U, typename V>\n'
            '[[clang::optnone]] T spvMulExtended(V l, V r)\n'
            '{\n'
            '    return T{U(l * r), U(mulhi(l, r))};\n'
            '}\n'
        )
        out = dmsh_rewrite.mul_extended(src)
        self.assertIn('spvMulExtended(uint l, uint r)', out)
        self.assertIn('spvMulExtended(int l, int r)', out)
        self.assertEqual(dmsh_rewrite.mul_extended(out), out)

    def test_nocontraction_inline_replaces_optnone_templates(self):
        src = (
            'template<typename T>\n'
            '[[clang::optnone]] T spvFAdd(T l, T r)\n'
            '{\n'
            '    return fma(T(1), l, r);\n'
            '}\n'
            'template<typename T>\n'
            '[[clang::optnone]] T spvFMul(T l, T r)\n'
            '{\n'
            '    return fma(l, r, T(0));\n'
            '}\n'
        )
        out = dmsh_rewrite.nocontraction_inline(src)
        self.assertNotIn('clang::optnone', out)
        self.assertIn('thread volatile float o = 1.0f;', out)
        self.assertIn('thread volatile float z = 0.0f;', out)
        self.assertEqual(dmsh_rewrite.nocontraction_inline(out), out)

    def test_ldsm_barriers_and_tg_fence(self):
        src = (
            'void dmsh_tg_fence()\n'
            '{\n'
            '    threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);\n'
            '}\n'
            'void f() { simdgroup_barrier(mem_flags::mem_threadgroup); }\n'
        )
        out1 = dmsh_rewrite.tg_fence(src)
        self.assertIn('thread_scope_simdgroup', out1)
        out2 = dmsh_rewrite.ldsm_barriers(out1)
        self.assertIn('simdgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup)', out2)


class TestHmmaAndFloatAddInvariants(unittest.TestCase):
    def test_hmma_bslots_reuse_and_bmovm_separation(self):
        helper = (
            '#include <metal_stdlib>\n'
            'using namespace metal;\n\n'
            'static inline __attribute__((always_inline))\n'
            'int dmsh_hmma16816_f16(thread const int& _10, thread const int& _11, thread const int& _12, '
            'thread const int& _13, thread const int& _14, thread const int& _15, thread const int& _16, '
            'thread const int& _17, thread const int& _18, thread const int& _19, thread const int& _20, '
            'thread const int& _21, thread const int& _22, thread const int& _23, thread const int& _24, '
            'thread const int& _25, thread const int& _26, thread const int& _28, thread const int& _29, '
            'thread int& _27, threadgroup spvUnsafeArray<uint, 1024>& _34)\n'
            '{\n'
            '    _27 = 0;\n'
            '    return 0;\n'
            '}\n\n'
            'kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])\n'
            '{\n'
            '    threadgroup spvUnsafeArray<uint, 1024> scr;\n'
            '    int l = 0, blk = 0, a0 = 1, a1 = 2, a2 = 3, a3 = 4, c0 = 0, c1 = 0, z = 0, d1 = 0;\n'
            '    int b0 = as_type<int>((*spvDescriptorSet0.cp_c3)._m0[0].x);\n'
            '    int b1 = as_type<int>((*spvDescriptorSet0.cp_c3)._m0[0].y);\n'
            '    int bx0 = as_type<int>((*spvDescriptorSet0.cp_c3)._m0[1].x);\n'
            '    int bx1 = as_type<int>((*spvDescriptorSet0.cp_c3)._m0[1].y);\n'
            '    int f_raw = 0;\n'
            '    int f_movm = 268435456;\n'
            '    int r0 = dmsh_hmma16816_f16(l, blk, a0, a1, a2, a3, b0, b1, c0, c1, f_raw, z, z, z, z, z, z, z, z, d1, scr);\n'
            '    int r1 = dmsh_hmma16816_f16(l, blk, a0, a1, a2, a3, int(b0), int(b1), c0, c1, f_raw, z, z, z, z, z, z, z, z, d1, scr);\n'
            '    int r2 = dmsh_hmma16816_f16(l, blk, a0, a1, a2, a3, b0, b1, c0, c1, f_movm, z, z, z, z, z, z, bx0, bx1, d1, scr);\n'
            '    int r3 = dmsh_hmma16816_f16(l, blk, a0, a1, a2, a3, b0, b1, c0, c1, f_movm, z, z, z, z, z, z, bx0, bx1, d1, scr);\n'
            '    (void)(r0 + r1 + r2 + r3);\n'
            '}\n'
        )
        out = dmsh_rewrite.hmma_msl(helper)
        self.assertIn('const bool uses_scratch =', out)
        # First raw pair gets bmode 0 (fill slot 0), second gets 1 (take slot 0)
        # First movm pair gets bmode 2 (fill slot 1), second gets 3 (take slot 1)
        self.assertIn(', dm_acc, dm_am, dm_bm, dm_dk, 0)', out)
        self.assertIn(', dm_acc, dm_am, dm_bm, dm_dk, 1)', out)
        self.assertIn(', dm_acc, dm_am, dm_bm, dm_dk, 2)', out)
        self.assertIn(', dm_acc, dm_am, dm_bm, dm_dk, 3)', out)
        self.assertIn('dm_bm[4]', out)

    def test_float_add_msl_rewrites_cas_loop_and_rejects_mismatch(self):
        ok_msl = (
            'using namespace metal;\n'
            'kernel void main0()\n'
            '{\n'
            '    bool _1;\n'
            '    do\n'
            '    {\n'
            '        float _2 = as_type<float>((*spvDescriptorSet0.cp_s0)._m0[0]);\n'
            '        float _3 = _2 + v;\n'
            '        uint _4 = as_type<uint>(_2);\n'
            '        uint _5;\n'
            '        do\n'
            '        {\n'
            '            _5 = _4;\n'
            '        } while (!atomic_compare_exchange_weak_explicit((device atomic_uint*)&(*spvDescriptorSet0.cp_s0)._m0[0], &_5, as_type<uint>(_3), memory_order_relaxed, memory_order_relaxed) && _5 == _4);\n'
            '        uint _6 = _5;\n'
            '        _1 = int(_6) != as_type<int>(_2);\n'
            '    } while (_1);\n'
            '}\n'
        )
        out = dmsh_rewrite.float_add_msl(ok_msl)
        self.assertIn('dm_atomic_add_f32((device atomic_float*)&(*spvDescriptorSet0.cp_s0)._m0[0], v);', out)
        self.assertIn('bool _1 = false;', out)
        self.assertIn('#define DM_ATOMIC_ADD_F32', out)
        # Mismatched load/CAS address must stay untouched
        bad_msl = ok_msl.replace('&_5', '&_5').replace('._m0[0], &_5', '._m0[1], &_5')
        self.assertEqual(dmsh_rewrite.float_add_msl(bad_msl), bad_msl)


class TestDiscardAndZSnap(unittest.TestCase):
    def test_discard_outputs_and_discard_unify(self):
        src = (
            'using namespace metal;\n'
            'struct main0_out { float4 m_0 [[color(0)]]; };\n'
            'fragment main0_out main0(float a [[user(locn0)]], float b [[user(locn1)]])\n'
            '{\n'
            '    main0_out out = {};\n'
            '    bool _1 = a < 0.0;\n'
            '    if (_1)\n'
            '    {\n'
            '        discard_fragment();\n'
            '    }\n'
            '    if (_1)\n'
            '    {\n'
            '        out.m_0 = float4(0.0);\n'
            '        return out;\n'
            '    }\n'
            '    bool _2 = b < 0.0;\n'
            '    if (_2)\n'
            '    {\n'
            '        discard_fragment();\n'
            '    }\n'
            '    if (_2)\n'
            '    {\n'
            '        out.m_0 = float4(1.0);\n'
            '        return out;\n'
            '    }\n'
            '    out.m_0 = float4(a, b, 0.0, 1.0);\n'
            '    return out;\n'
            '}\n'
        )
        out1, cleaned = dmsh_rewrite.discard_outputs(src)
        self.assertEqual(cleaned, 2)
        self.assertNotIn('out.m_0 = float4(0.0);', out1)
        out2, unified = dmsh_rewrite.discard_unify(out1)
        self.assertEqual(unified, 2)
        self.assertIn('bool dm_disc = false;', out2)
        self.assertIn('dm_disc |= (_1);', out2)
        self.assertIn('dm_disc |= (_2);', out2)
        self.assertEqual(out2.count('discard_fragment();'), 1)

    def test_frag_z_snap_pairs_depth_compare(self):
        src = (
            'using namespace metal;\n'
            'struct main0_out { float4 m_0 [[color(0)]]; };\n'
            'fragment main0_out main0(float4 gl_FragCoord [[position]])\n'
            '{\n'
            '    main0_out out = {};\n'
            '    float _1 = tex.sample(smp, uv).x;\n'
            '    float _2 = gl_FragCoord.z;\n'
            '    bool _3 = _2 > _1;\n'
            '    out.m_0 = _3 ? float4(1.0) : float4(0.0);\n'
            '    return out;\n'
            '}\n'
        )
        out, n = dmsh_rewrite.frag_z_snap(src)
        self.assertEqual(n, 1)
        self.assertIn('float dm_zw = fwidth(gl_FragCoord.z);', out)
        self.assertIn('float _2 = dm_zsnap(gl_FragCoord.z, _1, dm_zw);', out)


if __name__ == '__main__':
    unittest.main()
