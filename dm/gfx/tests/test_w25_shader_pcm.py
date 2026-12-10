"""Wave 25 Sub-track D: dmsh_pcomp.py Pass-as-Compute fleet expansion tests.

Covers:
1. depth2d / depth2d_array / depthcube / depthcube_array & texture1d / texture1d_array dm_qs overloads.
2. Non-float4 float varyings (float, float2, float3, float4 — same-width, sliced, zero-padded)
   and flat integer varyings (int/int2/int3/int4/uint/uint2/uint3/uint4, bitcast from float4, unmatched 0)
   plus refusal of non-flat integer inputs.
3. Exact signed 2x2 quad derivatives (dfdx, dfdy, fwidth) including nested calls, sample interaction,
   combined discard_fragment() + derivatives, and refusal when outside dm_body_main0.
4. macOS Metal 4 compilation and Apple Silicon GPU equivalence test (render pass vs dm_pc compute dispatch)
   gated on sys.platform == 'darwin'.
"""
import ast
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
TOOLS = ROOT / 'dm/gfx/tools'
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(ROOT / 'dm/ios/tools'))
import dmsh_pcomp  # noqa: E402


VS_MIXED_VARYINGS = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float v_s [[user(locn0)]];
    float2 v_uv [[user(locn1)]];
    float3 v_nrm [[user(locn2)]];
    float4 v_wide [[user(locn3)]];
    uint v_id [[user(locn4)]];
    int2 v_i2 [[user(locn5)]];
    uint4 v_u4 [[user(locn6)]];
    float4 v_bits [[user(locn7)]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.v_s = q.x * 0.5 + 0.25;
    out.v_uv = q;
    out.v_nrm = float3(q, 1.0);
    out.v_wide = float4(q, 0.25, 0.75);
    out.v_id = 7u;
    out.v_i2 = int2(-3, 5);
    out.v_u4 = uint4(11u, 22u, 33u, 44u);
    out.v_bits = float4(as_type<float>(99u), 0.0, 0.0, 1.0);
    return out;
}
'''

FS_MIXED_VARYINGS = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct spvDescriptorSetBuffer0
{
    texture2d<float> t0 [[id(0)]];
    sampler s0 [[id(1)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float f_s [[user(locn0)]];
    float2 f_uv [[user(locn1)]];
    float2 f_nrm_xy [[user(locn2), center_no_perspective]];
    float2 f_sliced [[user(locn3)]];
    uint f_id [[user(locn4), flat]];
    int2 f_i2 [[user(locn5), flat]];
    uint2 f_u2 [[user(locn6), flat]];
    uint f_bits [[user(locn7), flat]];
    uint f_unmatched_u [[user(locn8), flat]];
    int3 f_unmatched_i3 [[user(locn9), flat]];
    float4 f_padded [[user(locn1)]];
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float a = in.f_s + in.f_uv.x + in.f_nrm_xy.y + in.f_sliced.x + in.f_padded.w;
    float b = float(in.f_id + in.f_u2.x + in.f_bits + in.f_unmatched_u) + float(in.f_i2.x + in.f_unmatched_i3.z);
    out.m_0 = float4(a, b, 0.0, 1.0);
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''

VS_SIMPLE = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint m_tag [[user(locn1)]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.m_tag = 3u;
    return out;
}
'''

FS_DEPTH_AND_1D = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct spvDescriptorSetBuffer0
{
    depth2d<float> d2 [[id(0)]];
    depth2d_array<float> d2a [[id(1)]];
    depthcube<float> dc [[id(2)]];
    depthcube_array<float> dca [[id(3)]];
    texture1d<float> t1 [[id(4)]];
    texture1d_array<float> t1a [[id(5)]];
    sampler s0 [[id(6)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float2 m_uv [[user(locn0)]];
    uint m_tag [[user(locn1), flat]];
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float2 uv = in.m_uv;
    float3 dir = float3(uv, 1.0);
    float z = spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, int2(1, 0))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, level(0))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, level(1.0), int2(0, 1))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, bias(0.5))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, bias(0.5), int2(1, 1))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, gradient2d(float2(0.01, 0.0), float2(0.0, 0.01)))
            + spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv, gradient2d(float2(0.01, 0.0), float2(0.0, 0.01)), int2(1, 0));
    float za = spvDescriptorSet0.d2a.sample(spvDescriptorSet0.s0, uv, 0u)
             + spvDescriptorSet0.d2a.sample(spvDescriptorSet0.s0, uv, 0u, int2(1, 0))
             + spvDescriptorSet0.d2a.sample(spvDescriptorSet0.s0, uv, 0u, level(0))
             + spvDescriptorSet0.d2a.sample(spvDescriptorSet0.s0, uv, 0u, bias(0.5))
             + spvDescriptorSet0.d2a.sample(spvDescriptorSet0.s0, uv, 0u, gradient2d(float2(0.01), float2(0.01)));
    float zc = spvDescriptorSet0.dc.sample(spvDescriptorSet0.s0, dir)
             + spvDescriptorSet0.dc.sample(spvDescriptorSet0.s0, dir, level(0))
             + spvDescriptorSet0.dc.sample(spvDescriptorSet0.s0, dir, bias(0.5))
             + spvDescriptorSet0.dc.sample(spvDescriptorSet0.s0, dir, gradientcube(float3(0.01), float3(0.01)));
    float zca = spvDescriptorSet0.dca.sample(spvDescriptorSet0.s0, dir, 0u)
              + spvDescriptorSet0.dca.sample(spvDescriptorSet0.s0, dir, 0u, level(0))
              + spvDescriptorSet0.dca.sample(spvDescriptorSet0.s0, dir, 0u, bias(0.5))
              + spvDescriptorSet0.dca.sample(spvDescriptorSet0.s0, dir, 0u, gradientcube(float3(0.01), float3(0.01)));
    float4 c1 = spvDescriptorSet0.t1.sample(spvDescriptorSet0.s0, uv.x)
              + spvDescriptorSet0.t1a.sample(spvDescriptorSet0.s0, uv.x, 0u);
    out.m_0 = float4(z, za, zc + zca, c1.x + float(in.m_tag));
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''

FS_DERIVS = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct spvDescriptorSetBuffer0
{
    texture2d<float> t0 [[id(0)]];
    sampler s0 [[id(1)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float2 m_uv [[user(locn0)]];
    uint m_tag [[user(locn1), flat]];
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0, float4 gl_FragCoord)
{
    main0_out out = {};
    float2 uv = in.m_uv;
    float dx = dfdx(uv.x);
    float dy = dfdy(uv.y);
    float2 fw = fwidth(uv);
    float nested = dfdx(dfdy(uv.x * uv.y)) + fwidth(float2(uv.x, dfdx(uv.y))).y;
    float4 s = spvDescriptorSet0.t0.sample(spvDescriptorSet0.s0, uv + float2(dx, dy));
    out.m_0 = float4(dx, dy, fw.x + fw.y + nested, s.x + float(in.m_tag));
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    return dm_body_main0(in, spvDescriptorSet0, gl_FragCoord);
}
'''


def mac_metal():
    for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body:
        if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MAC_METAL' for t in n.targets):
            import dmsh_chain
            return eval(compile(ast.Expression(n.value), 'dmsh_build.py', 'eval'), {'dmsh_chain': dmsh_chain})
    raise AssertionError('no MAC_METAL in dmsh_build.py')


class W25ShaderPCM(unittest.TestCase):
    def test_depth_and_texture1d_overloads(self):
        msl, info = dmsh_pcomp.compose(VS_SIMPLE, FS_DEPTH_AND_1D)
        self.assertEqual(info['colors'], 1)
        self.assertEqual(info['entry'], 'dm_pc')
        for sig in (
            'float dm_qs(depth2d<float> t, sampler s, float2 c)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, int2 o)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, bias b)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, bias b, int2 o)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, level l)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, level l, int2 o)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, gradient2d g)',
            'float dm_qs(depth2d<float> t, sampler s, float2 c, gradient2d g, int2 o)',
            'float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a)',
            'float dm_qs(depth2d_array<float> t, sampler s, float2 c, uint a, level l, int2 o)',
            'float dm_qs(depthcube<float> t, sampler s, float3 c)',
            'float dm_qs(depthcube<float> t, sampler s, float3 c, gradientcube g)',
            'float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a)',
            'float dm_qs(depthcube_array<float> t, sampler s, float3 c, uint a, bias b)',
            'vec<T, 4> dm_qs(texture1d<T> t, sampler s, float c) { return t.sample(s, c); }',
            'vec<T, 4> dm_qs(texture1d_array<T> t, sampler s, float c, uint a) { return t.sample(s, c, a); }',
        ):
            self.assertIn(sig, msl)
        # All .sample calls inside namespace dm_f must have been rewritten to dm_qs
        ns_f = msl[msl.index('namespace dm_f {'):msl.index('struct dm_pc_blend')]
        self.assertNotIn('.sample(', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.d2, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.d2a, spvDescriptorSet0.s0, uv, 0u)', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.dc, spvDescriptorSet0.s0, dir)', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.dca, spvDescriptorSet0.s0, dir, 0u)', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.t1, spvDescriptorSet0.s0, uv.x)', ns_f)
        self.assertIn('dm_qs(spvDescriptorSet0.t1a, spvDescriptorSet0.s0, uv.x, 0u)', ns_f)

    def test_non_float4_and_flat_integer_varyings(self):
        msl, info = dmsh_pcomp.compose(VS_MIXED_VARYINGS, FS_MIXED_VARYINGS)
        self.assertEqual(info['colors'], 1)
        # Scalar float -> scalar float: NO invalid .x on scalar!
        self.assertIn('dm_in.f_s = dm_bp.x * dm_o0.v_s + dm_bp.y * dm_o1.v_s + dm_bp.z * dm_o2.v_s;', msl)
        self.assertNotIn('dm_o0.v_s.x', msl)
        # Same-width float2 -> float2: NO redundant .xy
        self.assertIn('dm_in.f_uv = dm_bp.x * dm_o0.v_uv + dm_bp.y * dm_o1.v_uv + dm_bp.z * dm_o2.v_uv;', msl)
        # Wider float3 -> float2 (center_no_perspective -> dm_bl + .xy)
        self.assertIn('dm_in.f_nrm_xy = (dm_bl.x * dm_o0.v_nrm + dm_bl.y * dm_o1.v_nrm + dm_bl.z * dm_o2.v_nrm).xy;', msl)
        # Wider float4 -> float2 (perspective -> dm_bp + .xy)
        self.assertIn('dm_in.f_sliced = (dm_bp.x * dm_o0.v_wide + dm_bp.y * dm_o1.v_wide + dm_bp.z * dm_o2.v_wide).xy;', msl)
        # Narrower float2 -> float4 (zero-padded)
        self.assertIn('dm_in.f_padded = float4(dm_bp.x * dm_o0.v_uv + dm_bp.y * dm_o1.v_uv + dm_bp.z * dm_o2.v_uv, 0.0, 0.0);', msl)
        # Flat integer same-width, sliced, bitcast from float4, and unmatched zero-init
        self.assertIn('dm_in.f_id = dm_o0.v_id;', msl)
        self.assertIn('dm_in.f_i2 = dm_o0.v_i2;', msl)
        self.assertIn('dm_in.f_u2 = dm_o0.v_u4.xy;', msl)
        self.assertIn('dm_in.f_bits = as_type<uint>(dm_o0.v_bits.x);', msl)
        self.assertIn('dm_in.f_unmatched_u = uint(0u);', msl)
        self.assertIn('dm_in.f_unmatched_i3 = int3(0);', msl)

    def test_non_flat_integer_input_refused(self):
        for bad_line in (
            '    uint m_tag [[user(locn1)]];',
            '    int m_tag [[user(locn1)]];',
            '    int4 m_tag [[user(locn1), center_no_perspective]];',
        ):
            bad_fs = FS_DEPTH_AND_1D.replace('    uint m_tag [[user(locn1), flat]];', bad_line)
            with self.assertRaises(ValueError, msg=bad_line) as ctx:
                dmsh_pcomp.compose(VS_SIMPLE, bad_fs)
            self.assertIn('non-flat integer', str(ctx.exception))

    def test_unsupported_varying_type_refused(self):
        bad_vs = VS_SIMPLE.replace('uint m_tag [[user(locn1)]];', 'half4 m_tag [[user(locn1)]];')
        with self.assertRaises(ValueError):
            dmsh_pcomp.compose(bad_vs, FS_DEPTH_AND_1D)

    def test_exact_signed_quad_derivatives_lowering(self):
        msl, info = dmsh_pcomp.compose(VS_SIMPLE, FS_DERIVS)
        self.assertTrue(info.get('deriv'))
        self.assertIn('quad_shuffle(v, ushort((qi & 2u) | 1u)) - quad_shuffle(v, ushort(qi & 2u))', msl)
        self.assertIn('quad_shuffle(v, ushort((qi & 1u) | 2u)) - quad_shuffle(v, ushort(qi & 1u))', msl)
        self.assertIn('abs(dm_dfdx(v, qi)) + abs(dm_dfdy(v, qi))', msl)
        self.assertIn('uint dm_qi)', msl)
        self.assertIn('dm_f::dm_body_main0(dm_in, dm_fset, dm_fc, dm_i);', msl)
        self.assertIn('float dx = dm_dfdx(uv.x, dm_qi);', msl)
        self.assertIn('float dy = dm_dfdy(uv.y, dm_qi);', msl)
        self.assertIn('float2 fw = dm_fwidth(uv, dm_qi);', msl)
        self.assertIn('dm_dfdx(dm_dfdy(uv.x * uv.y, dm_qi), dm_qi)', msl)
        self.assertIn('dm_fwidth(float2(uv.x, dm_dfdx(uv.y, dm_qi)), dm_qi).y', msl)
        ns_f = msl[msl.index('namespace dm_f {'):msl.index('struct dm_pc_blend')]
        self.assertNotRegex(ns_f, r'(?<![.\w])(dfdx|dfdy|fwidth)\s*\(')

    def test_deriv_and_discard_combined(self):
        fs_both = FS_DERIVS.replace('    float dx =', '    if (uv.x < 0.0) discard_fragment();\n    float dx =')
        msl, info = dmsh_pcomp.compose(VS_SIMPLE, fs_both)
        self.assertTrue(info.get('deriv'))
        self.assertIn('thread bool& dm_killed, uint dm_qi)', msl)
        self.assertIn('dm_f::dm_body_main0(dm_in, dm_fset, dm_fc, dm_killed, dm_i);', msl)
        self.assertIn('dm_killed = true;', msl)
        self.assertIn('bool dm_pass = dm_cov && !dm_killed;', msl)
        self.assertNotIn('discard_fragment', msl)

    def test_deriv_outside_body_refused(self):
        helper = 'static inline float bad_helper(float x) { return dfdx(x); }\n\n'
        bad_fs = FS_DERIVS.replace('static __attribute__((always_inline)) main0_out dm_body_main0', helper + 'static __attribute__((always_inline)) main0_out dm_body_main0')
        with self.assertRaises(ValueError) as ctx:
            dmsh_pcomp.compose(VS_SIMPLE, bad_fs)
        self.assertIn('outside dm_body_main0', str(ctx.exception))

        # Direct gradient_samples() still refuses bare dfdx/dfdy/fwidth
        for snippet in ('a = dfdx(x);', 'a = dfdy(x);', 'a = fwidth(x);'):
            with self.assertRaises(ValueError):
                dmsh_pcomp.gradient_samples(snippet)

    def test_signed_quad_math_model(self):
        # Verify exact signed finite-difference formulas across all 4 lanes of a 2x2 quad:
        # lane 0=(x0,y0), lane 1=(x0+1,y0), lane 2=(x0,y0+1), lane 3=(x0+1,y0+1)
        vals = [1.0, 4.0, 10.0, 17.0]  # dx top=3.0, dx bot=7.0; dy left=9.0, dy right=13.0
        for qi in range(4):
            dx = vals[(qi & 2) | 1] - vals[qi & 2]
            dy = vals[(qi & 1) | 2] - vals[qi & 1]
            fw = abs(dx) + abs(dy)
            self.assertEqual(dx, 3.0 if qi < 2 else 7.0)
            self.assertEqual(dy, 9.0 if (qi & 1) == 0 else 13.0)
            self.assertEqual(fw, abs(3.0 if qi < 2 else 7.0) + abs(9.0 if (qi & 1) == 0 else 13.0))

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'macOS Metal 4 GPU equivalence test')
    def test_macos_metal4_compile_and_gpu_equivalence(self):
        import ios_metal

        # 1. Compile all three composed kernels with both macOS Metal 4 and iOS Metal compilers.
        cases = [
            ('depth1d', VS_SIMPLE, FS_DEPTH_AND_1D),
            ('varyings', VS_MIXED_VARYINGS, FS_MIXED_VARYINGS),
            ('derivs', VS_SIMPLE, FS_DERIVS),
        ]
        with tempfile.TemporaryDirectory() as td:
            for name, vs_s, fs_s in cases:
                msl, _ = dmsh_pcomp.compose(vs_s, fs_s)
                mp = Path(td) / f'{name}.metal'
                mp.write_text(msl)
                for cmd in (mac_metal(), ios_metal.METAL):
                    r = subprocess.run(cmd + [str(mp), '-o', str(Path(td) / f'{name}.air')], capture_output=True, text=True)
                    self.assertEqual(r.returncode, 0, f'{name} failed: {r.stderr[-2000:]}')

            # 2. Live Apple Silicon GPU equivalence: Render Pass vs dm_pc Compute Dispatch
            # Exercises non-float4 varyings (float2), flat uint varying, depth2d.sample, texture1d.sample, and exact signed dfdx/dfdy/fwidth.
            vs_eq = VS_SIMPLE
            fs_eq = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct spvDescriptorSetBuffer0
{
    depth2d<float> d2 [[id(0)]];
    texture1d<float> t1 [[id(1)]];
    sampler s0 [[id(2)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float2 m_uv [[user(locn0)]];
    uint m_tag [[user(locn1), flat]];
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float2 uv = in.m_uv;
    float qx = dfdx(uv.x * uv.x + 2.0 * uv.x);
    float qy = dfdy(uv.y * uv.y - 3.0 * uv.y);
    float fw = fwidth(uv.x * 5.0 - uv.y * 7.0);
    float d = spvDescriptorSet0.d2.sample(spvDescriptorSet0.s0, uv);
    float4 lut = spvDescriptorSet0.t1.sample(spvDescriptorSet0.s0, uv.x);
    out.m_0 = float4(qx, qy, fw + d, lut.x + float(in.m_tag));
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''
            pc_msl, _ = dmsh_pcomp.compose(vs_eq, fs_eq)
            libs = {}
            for tag, src in (('vs', vs_eq), ('fs', fs_eq), ('pc', pc_msl)):
                mp = Path(td) / f'eq_{tag}.metal'
                air = Path(td) / f'eq_{tag}.air'
                lib = Path(td) / f'eq_{tag}.metallib'
                mp.write_text(src)
                subprocess.run(mac_metal() + [str(mp), '-o', str(air)], check=True)
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air), '-o', str(lib)], check=True)
                libs[tag] = str(lib)

            runner_m = Path(td) / 'gpu_eq.m'
            runner_bin = Path(td) / 'gpu_eq'
            runner_m.write_text(r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>
#include <stdio.h>

struct dm_pc_blend { simd_uint4 a; simd_uint4 b; };
struct dm_pc_draw {
    simd_float4 vp;
    simd_float2 dr;
    simd_uint4 rect;
    simd_uint2 base;
    uint32_t first;
    int32_t base_vertex;
    uint32_t base_instance;
    uint32_t itype;
    uint64_t ib;
    uint32_t cull;
    uint32_t ccw;
    uint32_t count;
    uint32_t strip;
    uint64_t vis;
    uint32_t zf;
    uint32_t zq;
    simd_float4 bc;
    struct dm_pc_blend bl[8];
};
struct fs_args { uint64_t d2; uint64_t t1; uint64_t s0; };

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("NO_GPU\n"); return 0; }
        NSError *err = nil;
        id<MTLLibrary> libV = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
        id<MTLLibrary> libF = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]] error:&err];
        id<MTLLibrary> libP = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[3]]] error:&err];
        uint32_t W = 64, H = 64;

        MTLTextureDescriptor *tdD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
        tdD.storageMode = MTLStorageModeShared; tdD.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> texD = [dev newTextureWithDescriptor:tdD];
        float *dbuf = (float *)malloc(W * H * sizeof(float));
        for (uint32_t y = 0; y < H; y++) for (uint32_t x = 0; x < W; x++) dbuf[y * W + x] = (float)(x + y) / (float)(W + H);
        [texD replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:dbuf bytesPerRow:W * 4];

        MTLTextureDescriptor *td1 = [MTLTextureDescriptor new];
        td1.textureType = MTLTextureType1D; td1.pixelFormat = MTLPixelFormatRGBA32Float;
        td1.width = W; td1.storageMode = MTLStorageModeShared; td1.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex1 = [dev newTextureWithDescriptor:td1];
        float *t1buf = (float *)malloc(W * 4 * sizeof(float));
        for (uint32_t x = 0; x < W; x++) { t1buf[x*4+0] = (float)x / (float)W; t1buf[x*4+1] = 0.25f; t1buf[x*4+2] = 0.5f; t1buf[x*4+3] = 1.0f; }
        [tex1 replaceRegion:MTLRegionMake1D(0, W) mipmapLevel:0 withBytes:t1buf bytesPerRow:0];

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

        struct fs_args fargs = { texD.gpuResourceID._impl, tex1.gpuResourceID._impl, smp.gpuResourceID._impl };
        id<MTLBuffer> bArgs = [dev newBufferWithBytes:&fargs length:sizeof(fargs) options:MTLResourceStorageModeShared];

        MTLTextureDescriptor *tdC = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        tdC.storageMode = MTLStorageModeShared; tdC.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        id<MTLTexture> texRef = [dev newTextureWithDescriptor:tdC];
        id<MTLTexture> texPC  = [dev newTextureWithDescriptor:tdC];

        MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
        rpd.vertexFunction = [libV newFunctionWithName:@"main0"];
        rpd.fragmentFunction = [libF newFunctionWithName:@"main0"];
        rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
        id<MTLComputePipelineState> cpso = [dev newComputePipelineStateWithFunction:[libP newFunctionWithName:@"dm_pc"] error:&err];
        if (!rpso || !cpso) { fprintf(stderr, "PSO err: %s\n", err.localizedDescription.UTF8String); return 2; }

        struct dm_pc_draw dr = {0};
        dr.vp = simd_make_float4(0.f, 0.f, (float)W, (float)H);
        dr.dr = simd_make_float2(0.f, 1.f);
        dr.rect = simd_make_uint4(0, 0, W, H);
        dr.base = simd_make_uint2(0, 0);
        dr.count = 3;
        dr.bl[0].b = simd_make_uint4(0, 0, 15, 0);
        id<MTLBuffer> bDraw = [dev newBufferWithBytes:&dr length:sizeof(dr) options:MTLResourceStorageModeShared];

        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = texRef; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:rpso];
        [re setFragmentBuffer:bArgs offset:0 atIndex:0];
        [re useResource:texD usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [re useResource:tex1 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];

        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:cpso];
        [ce setBuffer:bArgs offset:0 atIndex:13];
        [ce setBuffer:bDraw offset:0 atIndex:12];
        [ce setTexture:texPC atIndex:0];
        [ce setTexture:texPC atIndex:8];
        [ce setTexture:texD atIndex:16];
        [ce useResource:texD usage:MTLResourceUsageRead];
        [ce useResource:tex1 usage:MTLResourceUsageRead];
        [ce dispatchThreadgroups:MTLSizeMake(W / 8, H / 8, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];

        [cb commit]; [cb waitUntilCompleted];
        float *refPx = (float *)malloc(W * H * 16), *pcPx = (float *)malloc(W * H * 16);
        [texRef getBytes:refPx bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [texPC  getBytes:pcPx  bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        float maxErr = 0.f; uint32_t bad = 0;
        for (uint32_t i = 0; i < W * H * 4; i++) {
            float d = fabsf(refPx[i] - pcPx[i]);
            if (d > maxErr) maxErr = d;
            if (d > 1e-4f || isnan(d)) bad++;
        }
        printf("OK maxErr=%.7g bad=%u\n", maxErr, bad);
    }
    return 0;
}
''')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal', str(runner_m), '-o', str(runner_bin)], check=True)
            out = subprocess.run([str(runner_bin), libs['vs'], libs['fs'], libs['pc']], capture_output=True, text=True, check=True).stdout.strip()
            if out != 'NO_GPU':
                self.assertIn('bad=0', out, f'GPU render vs dm_pc mismatch: {out}')


if __name__ == '__main__':
    unittest.main()
