#!/usr/bin/env python3
"""Wave 63 Track 1 regression suite:
  1. dmsh_build.py wiring of shfl_native / fswzadd_fold (non-VS/DS, before dmsh_metalwa) + bitcast_roundtrip / brev_flo_ctz.
  2. dmsh_fetch.py & dmsh_reflect.py: non-flat interpolation qualifiers, parenthesized / fma _frag_pos, Ryujinx TexelFetchScale frag_pix.
  3. dmsh_wide.py: inline shifted + constant _m0[w] + 4B-aligned packed_uint2/3/4 runs with store/barrier/volatile stops.
  4. dmsh_rewrite.py: SSA int/uint->float->int/uint bitcast round-trips (preserving Maxwell .FTZ ternaries), BREV+FLO -> ctz,
     and extended segment-partitioned discard_unify (single & multi-discard, main0_out & void, MIT port of seedds/nxnative 75505cb).
  5. dmsh_geometry.py: >= 1 trb_data declarations and arbitrary spvDescriptorSetN. prefix preservation (first reported by S2Arm).
  6. dmsh_pcomp.py & pso_offline.py: quad_shuffle/quad_shuffle_xor/quad_broadcast + quad-only gl_SubgroupInvocationID (dm_l & 3u),
     and K<TAB><vk><TAB><fk> pass-as-compute manifest row precompilation with unspecialized dm_pc (off = 0).
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_abi as abi          # noqa: E402
import dmsh_chain               # noqa: E402
import dmsh_fetch               # noqa: E402
import dmsh_geometry            # noqa: E402
import dmsh_pcomp               # noqa: E402
import dmsh_reflect             # noqa: E402
import dmsh_rewrite             # noqa: E402
import dmsh_wide                # noqa: E402
import pso_offline              # noqa: E402

HEAD = '#include <metal_stdlib>\n#include <simd/simd.h>\n\nusing namespace metal;\n\n'
HAS_METAL = os.environ.get('DMSH_TEST_METAL') == '1' and bool(shutil.which('xcrun')) and sys.platform == 'darwin'


def compile_metal_air(src, sdk='macosx'):
    with tempfile.TemporaryDirectory(prefix='w63_mtl_') as d:
        p = Path(d) / 's.metal'
        out = Path(d) / 's.air'
        p.write_text(src, encoding='utf-8')
        min_flag = dmsh_chain.MAC_MIN_FLAG if sdk == 'macosx' else '-mios-version-min=27.2'
        r = subprocess.run(
            ['xcrun', '-sdk', sdk, 'metal', '-std=metal4.1', min_flag, '-c', '-O1',
             '-Wall', '-Wno-unused-variable', f'-fmodules-cache-path={d}', str(p), '-o', str(out)],
            capture_output=True, text=True,
        )
        return r.returncode, r.stderr


def build_metallib(src, dst, sdk='macosx'):
    with tempfile.TemporaryDirectory(prefix='w63_lib_') as d:
        p = Path(d) / 's.metal'
        air = Path(d) / 's.air'
        p.write_text(src, encoding='utf-8')
        min_flag = dmsh_chain.MAC_MIN_FLAG if sdk == 'macosx' else '-mios-version-min=27.2'
        subprocess.run(
            ['xcrun', '-sdk', sdk, 'metal', '-std=metal4.1', min_flag, '-c', '-O1',
             f'-fmodules-cache-path={d}', str(p), '-o', str(air)],
            check=True, capture_output=True, text=True,
        )
        subprocess.run(['xcrun', '-sdk', sdk, 'metallib', str(air), '-o', str(dst)], check=True, capture_output=True, text=True)


class TestBuildPipelineWiring(unittest.TestCase):
    def test_shfl_and_fswzadd_wired_before_metalwa_for_non_vs_ds(self):
        src = (TOOLS / 'dmsh_build.py').read_text(encoding='utf-8')
        i_gather = src.index('dmsh_rewrite.gather_offsets(src)')
        i_shfl = src.index('dmsh_rewrite.shfl_native(src)')
        i_fswz = src.index('dmsh_rewrite.fswzadd_fold(src)')
        i_bc = src.index('dmsh_rewrite.bitcast_roundtrip(src)')
        i_brev = src.index('dmsh_rewrite.brev_flo_ctz(src)')
        i_wa = src.index('dmsh_metalwa.apply(src)')
        self.assertLess(i_gather, i_shfl)
        self.assertLess(i_shfl, i_fswz)
        self.assertLess(i_fswz, i_bc)
        self.assertLess(i_bc, i_brev)
        self.assertLess(i_brev, i_wa)
        between = src[i_gather:i_bc]
        self.assertIn("if j['stage'] not in ('vs', 'ds'):", between)


class TestTileFetchAndReflect(unittest.TestCase):
    BINDINGS = [{'kind': abi.KIND_TEX, 'msl_name': 'fp_t0', 'reg': 0}]

    VS_TMPL = HEAD + '''struct main0_out
{
    float4 m_3 [[user(locn0)%s]];
    float4 gl_Position [[position, invariant]];
};

struct main0_in
{
    float4 m_0 [[attribute(0)]];
    float4 m_1 [[attribute(1)]];
};

vertex main0_out main0(main0_in in [[stage_in]])
{
    main0_out out = {};
    float _10 = in.m_0.x;
    float _11 = in.m_0.y;
    float _12 = in.m_0.z;
    float _13 = in.m_0.w;
    out.gl_Position.x = _10;
    out.gl_Position.y = _11;
    out.gl_Position.z = _12;
    out.gl_Position.w = _13;
    float _20 = in.m_1.x;
    float _21 = in.m_1.y;
    out.m_3.x = _20;
    out.m_3.y = _21;
    return out;
}
'''

    FS_UV_TMPL = HEAD + '''struct spvDescriptorSetBuffer0
{
    texture2d<float> fp_t0 [[id(0)]];
    sampler fp_s0 [[id(1)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float4 m_3 [[user(locn0)%s]];
};

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float _10 = in.m_3.x;
    float _11 = in.m_3.y;
    float2 _12 = float2(_10, _11);
    out.m_0 = spvDescriptorSet0.fp_t0.sample(spvDescriptorSet0.fp_s0, select(_12, float2(0.0), isnan(_12)));
    return out;
}
'''

    FS_FPOS_BASE = HEAD + '''struct _cb { float4 _m0[8]; };
struct _sup { float4 _m0[1]; float4 _m5[1]; };
struct spvDescriptorSetBuffer0
{
    constant _sup* support_buffer [[id(0)]];
    constant _cb* fp_c3 [[id(1)]];
    texture2d<float> fp_t0 [[id(2)]];
    sampler fp_s0 [[id(3)]];
};
struct main0_out
{
    float4 m_0 [[color(0)]];
};
fragment main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    %s
    out.m_0 = spvDescriptorSet0.fp_t0.sample(spvDescriptorSet0.fp_s0, _20);
    return out;
}
'''

    FS_TFS_BASE = HEAD + '''struct _sup { float4 _m0[1]; float4 _m5[1]; };
struct spvDescriptorSetBuffer0
{
    constant _sup* support_buffer [[id(0)]];
    texture2d<float> fp_t0 [[id(1)]];
};
struct main0_out
{
    float4 m_0 [[color(0)]];
};
static inline int TexelFetchScale(int c, int idx, int comp, constant _sup* sup, float4 fc) { return c; }
fragment main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    %s
    return out;
}
'''

    def test_non_flat_interpolation_attributes_unlocked_and_flat_rejected(self):
        quals = (
            ', center_no_perspective',
            ', centroid_perspective',
            ', centroid_no_perspective',
            ', sample_perspective',
            ', sample_no_perspective',
        )
        for q in quals:
            with self.subTest(qual=q):
                vs = self.VS_TMPL % q
                rf = dmsh_reflect.raster_facts('vs', vs)
                self.assertEqual(rf.get('uv_from_attr'), {'0': 1})
                fs = self.FS_UV_TMPL % q
                v, meta = dmsh_fetch.fold(fs, self.BINDINGS)
                self.assertIsNotNone(v, meta)
                self.assertEqual(meta['calls'], [{'fc': 0, 'tex_reg': 0, 'varying_locn': 0}])
                if HAS_METAL:
                    rc, err = compile_metal_air(v)
                    self.assertEqual(rc, 0, err)
        # `flat` must remain rejected
        rf_flat = dmsh_reflect.raster_facts('vs', self.VS_TMPL % ', flat')
        self.assertEqual(rf_flat.get('uv_from_attr'), {})
        v_flat, why = dmsh_fetch.fold(self.FS_UV_TMPL % ', flat', self.BINDINGS)
        self.assertIsNone(v_flat)
        self.assertEqual(why, 'no rewritable sample')

    def test_frag_pos_parenthesized_and_fma_forms(self):
        good_bodies = (
            '''float _10 = (gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x) * (*spvDescriptorSet0.fp_c3)._m0[2].x;
    float _11 = (gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].y) * (*spvDescriptorSet0.fp_c3)._m0[2].y;
    float2 _20 = float2(_10, _11);''',
            '''float _10 = (*spvDescriptorSet0.fp_c3)._m0[2].x * (gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x);
    float _11 = (*spvDescriptorSet0.fp_c3)._m0[2].y * (gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].x);
    float2 _20 = float2(_10, _11);''',
            '''float _10 = gl_FragCoord.x * (*spvDescriptorSet0.fp_c3)._m0[2].x;
    float _11 = gl_FragCoord.y * (*spvDescriptorSet0.fp_c3)._m0[2].y;
    float2 _20 = float2(_10, _11);''',
            '''float _10 = fma(gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x, (*spvDescriptorSet0.fp_c3)._m0[2].x, 0.0);
    float _11 = fma((*spvDescriptorSet0.fp_c3)._m0[2].y, gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].y, 0.0f);
    float2 _20 = float2(_10, _11);''',
        )
        for body in good_bodies:
            with self.subTest(body=body[:50]):
                v, meta = dmsh_fetch.fold(self.FS_FPOS_BASE % body, self.BINDINGS)
                self.assertIsNotNone(v, meta)
                self.assertEqual(meta['calls'], [{'fc': 0, 'tex_reg': 0, 'frag_pos': [[0, 2, 0], [0, 2, 1]]}])
        bad_fma = '''float _10 = fma(gl_FragCoord.x, (*spvDescriptorSet0.fp_c3)._m0[2].x, 0.5);
    float _11 = fma(gl_FragCoord.y, (*spvDescriptorSet0.fp_c3)._m0[2].y, 0.0);
    float2 _20 = float2(_10, _11);'''
        _, meta_bad = dmsh_fetch.fold(self.FS_FPOS_BASE % bad_fma, self.BINDINGS)
        if isinstance(meta_bad, dict):
            self.assertFalse(any('frag_pos' in c for c in meta_bad['calls']))

    def test_texel_fetch_scale_frag_pix(self):
        good_bodies = (
            '''int _10 = TexelFetchScale(int(gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x), 0, 0, spvDescriptorSet0.support_buffer, gl_FragCoord);
    int _11 = TexelFetchScale(int(gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].y), 0, 1, spvDescriptorSet0.support_buffer, gl_FragCoord);
    out.m_0 = spvDescriptorSet0.fp_t0.read(uint2(int2(_10, _11)), 0);''',
            '''float _30 = (*spvDescriptorSet0.support_buffer)._m5[0].x;
    float _31 = 1.0 / _30;
    int _32 = int(gl_FragCoord.x * _31);
    int _33 = int(_31 * gl_FragCoord.y);
    int _10 = TexelFetchScale(_32, 0, 0, spvDescriptorSet0.support_buffer, gl_FragCoord);
    int _11 = TexelFetchScale(_33, 0, 1, spvDescriptorSet0.support_buffer, gl_FragCoord);
    out.m_0 = spvDescriptorSet0.fp_t0.read(uint2(uint(_10), uint(_11)), 0);''',
            '''float2 _40 = gl_FragCoord.xy / (*spvDescriptorSet0.support_buffer)._m5[0].xy;
    int2 _41 = int2(_40);
    int _10 = TexelFetchScale(_41.x, 0, 0, spvDescriptorSet0.support_buffer, gl_FragCoord);
    int _11 = TexelFetchScale(_41.y, 0, 1, spvDescriptorSet0.support_buffer, gl_FragCoord);
    out.m_0 = spvDescriptorSet0.fp_t0.read(uint2(int2(_10, _11)), 0);''',
        )
        for body in good_bodies:
            with self.subTest(body=body[:48]):
                src = self.FS_TFS_BASE % body
                v, meta = dmsh_fetch.fold(src, self.BINDINGS)
                self.assertIsNotNone(v, meta)
                self.assertEqual(meta['calls'], [{'fc': 0, 'tex_reg': 0, 'tiled': 1, 'coord': 'frag_pix'}])
                if HAS_METAL:
                    rc, err = compile_metal_air(v)
                    self.assertEqual(rc, 0, err)
        bad_bodies = (
            '''int _10 = TexelFetchScale(int(gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x) + 1, 0, 0, spvDescriptorSet0.support_buffer, gl_FragCoord);
    int _11 = TexelFetchScale(int(gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].y), 0, 1, spvDescriptorSet0.support_buffer, gl_FragCoord);
    out.m_0 = spvDescriptorSet0.fp_t0.read(uint2(int2(_10, _11)), 0);''',
            '''int _10 = TexelFetchScale(int(gl_FragCoord.x / (*spvDescriptorSet0.support_buffer)._m5[0].x), 0, 1, spvDescriptorSet0.support_buffer, gl_FragCoord);
    int _11 = TexelFetchScale(int(gl_FragCoord.y / (*spvDescriptorSet0.support_buffer)._m5[0].y), 0, 0, spvDescriptorSet0.support_buffer, gl_FragCoord);
    out.m_0 = spvDescriptorSet0.fp_t0.read(uint2(int2(_10, _11)), 0);''',
        )
        for body in bad_bodies:
            self.assertEqual(dmsh_fetch.fold(self.FS_TFS_BASE % body, self.BINDINGS), (None, 'no rewritable sample'))


class TestWideLoadsExtended(unittest.TestCase):
    BASE = HEAD + '''struct _29 { uint _m0[1]; };
struct spvDescriptorSetBuffer0
{
    const device _29* fp_s0 [[id(0)]];
    device _29* fp_s1 [[id(1)]];
};
struct main0_out
{
    float4 m_0 [[color(0)]];
};
fragment main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    int _base = int(gl_FragCoord.x) * 16;
    %s
    return out;
}
'''

    def test_inline_shifted_and_4b_aligned_runs(self):
        body = '''float _a = as_type<float>((*spvDescriptorSet0.fp_s0)._m0[int(uint(_base) >> uint(2))]);
    float _b = as_type<float>((*spvDescriptorSet0.fp_s0)._m0[int(uint(_base + 4) >> uint(2))]);
    float _c = as_type<float>((*spvDescriptorSet0.fp_s0)._m0[int(uint(_base + 20) >> uint(2))]);
    float _d = as_type<float>((*spvDescriptorSet0.fp_s0)._m0[int(uint(_base + 24) >> uint(2))]);
    float _e = as_type<float>((*spvDescriptorSet0.fp_s0)._m0[int(uint(_base + 28) >> uint(2))]);
    out.m_0 = float4(_a + _b, _c, _d, _e);'''
        out = dmsh_wide.wide_loads(self.BASE % body)
        self.assertIn('packed_uint2 _dmw0 = *(const device packed_uint2*)&(*spvDescriptorSet0.fp_s0)._m0[int(uint(_base) >> uint(2))];', out)
        self.assertIn('packed_uint3 _dmw1 = *(const device packed_uint3*)&(*spvDescriptorSet0.fp_s0)._m0[int(uint(_base + 20) >> uint(2))];', out)
        promoted = dmsh_wide.constant_reads(out, {0})
        self.assertIn('*(constant packed_uint2*)', promoted)
        self.assertIn('*(constant packed_uint3*)', promoted)
        if HAS_METAL:
            rc, err = compile_metal_air(promoted)
            self.assertEqual(rc, 0, err)

    def test_constant_word_runs_without_shift_and_safety_stops(self):
        body = '''uint _a = (*spvDescriptorSet0.fp_s0)._m0[1];
    uint _b = (*spvDescriptorSet0.fp_s0)._m0[2];
    uint _c = (*spvDescriptorSet0.fp_s0)._m0[3];
    uint _d = (*spvDescriptorSet0.fp_s0)._m0[4];
    out.m_0 = float4(float(_a), float(_b), float(_c), float(_d));'''
        src = self.BASE % body
        self.assertNotIn(' >> uint(2)', src)
        out = dmsh_wide.wide_loads(src)
        self.assertIn('packed_uint4 _dmw0 = *(const device packed_uint4*)&(*spvDescriptorSet0.fp_s0)._m0[1];', out)
        if HAS_METAL:
            rc, err = compile_metal_air(out)
            self.assertEqual(rc, 0, err)
        for stop in (
            '(*spvDescriptorSet0.fp_s1)._m0[0] = 1u;',
            'threadgroup_barrier(mem_flags::mem_device);',
            'uint _v = *(const device volatile uint*)&(*spvDescriptorSet0.fp_s1)._m0[0];',
        ):
            guarded = '''uint _a = (*spvDescriptorSet0.fp_s0)._m0[1];
    %s
    uint _b = (*spvDescriptorSet0.fp_s0)._m0[2];
    out.m_0 = float4(float(_a), float(_b), 0.0, 1.0);''' % stop
            self.assertNotIn('_dmw', dmsh_wide.wide_loads(self.BASE % guarded), stop)


class TestBitcastAndBrevFlo(unittest.TestCase):
    def test_bitcast_roundtrip_and_preserves_ftz_ternaries(self):
        src = HEAD + '''kernel void main0(device uint* out [[buffer(0)]], uint tid [[thread_position_in_grid]])
{
    uint _10 = out[tid];
    float _11 = as_type<float>(_10);
    uint _12 = as_type<uint>(_11);
    int _20 = int(tid);
    float _21 = as_type<float>(_20);
    float _22 = _21;
    uint _23 = as_type<uint>(_22);
    // Maxwell .FTZ subnormal flush ternary MUST stay untouched
    float _30 = as_type<float>(_10);
    float _31 = (abs(_30) < 1.17549435e-38f) ? 0.0f : _30;
    uint _32 = as_type<uint>(_31);
    out[tid] = _12 + _23 + _32 + as_type<uint>(as_type<float>(uint(tid + 1u)));
}
'''
        rewritten, k = dmsh_rewrite.bitcast_roundtrip(src)
        self.assertGreaterEqual(k, 3)
        self.assertIn('uint _12 = _10;', rewritten)
        self.assertIn('uint _23 = uint(_20);', rewritten)
        self.assertNotIn('float _11 = as_type<float>(_10);', rewritten)
        self.assertNotIn('float _21 = as_type<float>(_20);', rewritten)
        self.assertNotIn('float _22 = _21;', rewritten)
        self.assertIn('(abs(_30) < 1.17549435e-38f) ? 0.0f : _30', rewritten)
        self.assertIn('uint _32 = as_type<uint>(_31);', rewritten)
        if HAS_METAL:
            rc, err = compile_metal_air(rewritten)
            self.assertEqual(rc, 0, err)

    def test_brev_flo_ctz_folds_flosh_and_bare_flo(self):
        src = HEAD + '''template<typename T>
inline T spvFindUMSB(T x)
{
    return select(clz(T(0)) - (clz(x) + T(1)), T(-1), x == T(0));
}

kernel void main0(device int* out [[buffer(0)]], device uint* inp [[buffer(1)]], uint tid [[thread_position_in_grid]])
{
    uint _10 = inp[tid];
    int _11 = int(spvFindUMSB(uint(reverse_bits(int(_10)))));
    int _12 = (_11 != (-1)) ? (_11 ^ 31) : _11;
    uint _20 = reverse_bits(_10);
    uint _21 = spvFindUMSB(_20);
    bool _22 = _21 != 4294967295u;
    uint _23 = _22 ? (_21 ^ 31u) : _21;
    uint _30 = spvFindUMSB(uint(reverse_bits(int(_10))));
    out[tid] = _12 + int(_23) + int(_30);
}
'''
        rewritten, k = dmsh_rewrite.brev_flo_ctz(src)
        self.assertEqual(k, 3)
        self.assertIn('int _12 = select(int(ctz(uint(_10))), -1, uint(_10) == 0u);', rewritten)
        self.assertIn('uint _23 = select(ctz(uint(_10)), 4294967295u, uint(_10) == 0u);', rewritten)
        self.assertIn('uint _30 = select(31u - ctz(uint(_10)), ~0u, uint(_10) == 0u);', rewritten)
        self.assertNotIn('reverse_bits(', rewritten)
        if HAS_METAL:
            rc, err = compile_metal_air(rewritten)
            self.assertEqual(rc, 0, err)


class TestDiscardUnifyExtended(unittest.TestCase):
    def test_single_discard_deferred_past_implicit_sample_and_void_main0(self):
        src_out = HEAD + '''struct main0_out
{
    float4 m_0 [[color(0)]];
};

fragment main0_out main0(texture2d<float> t0 [[texture(0)]], sampler s0 [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    bool _10 = gl_FragCoord.x < 1.0;
    if (_10)
    {
        discard_fragment();
    }
    if (_10)
    {
        return out;
    }
    float4 _20 = t0.sample(s0, gl_FragCoord.xy);
    out.m_0 = _20;
    return out;
}
'''
        out, k = dmsh_rewrite.discard_unify(src_out)
        self.assertEqual(k, 1)
        self.assertIn('    bool dm_disc = false;\n', out)
        self.assertIn('    dm_disc |= (_10);\n', out)
        self.assertLess(out.index('t0.sample(s0, gl_FragCoord.xy)'), out.index('discard_fragment();'))
        self.assertEqual(dmsh_rewrite.discard_unify(out), (out, 0))
        if HAS_METAL:
            rc, err = compile_metal_air(out)
            self.assertEqual(rc, 0, err)

        # Void main0 with single discard + dfdx before a device memory write barrier
        src_void = HEAD + '''fragment void main0(device float* dst [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    bool _10 = gl_FragCoord.x < 1.0;
    if (_10)
    {
        discard_fragment();
    }
    float _20 = dfdx(gl_FragCoord.x);
    if (_20 > 2.0)
    {
        dst[0] = _20;
    }
}
'''
        out_v, kv = dmsh_rewrite.discard_unify(src_void)
        self.assertEqual(kv, 1)
        self.assertIn('    bool dm_disc = false;\n', out_v)
        self.assertIn('    dm_disc |= (_10);\n', out_v)
        self.assertLess(out_v.index('dfdx(gl_FragCoord.x)'), out_v.index('discard_fragment();'))
        self.assertLess(out_v.index('discard_fragment();'), out_v.index('dst[0] = _20;'))
        if HAS_METAL:
            rc, err = compile_metal_air(out_v)
            self.assertEqual(rc, 0, err)

    def test_local_helper_deriv_and_explicit_lod_ignored_and_simd_helper_stops_segment(self):
        src_helper = HEAD + '''static inline float4 sample_helper(texture2d<float> t, sampler s, float2 uv)
{
    return t.sample(s, uv);
}

struct main0_out
{
    float4 m_0 [[color(0)]];
};

fragment main0_out main0(texture2d<float> t0 [[texture(0)]], sampler s0 [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    bool _10 = gl_FragCoord.x < 1.0;
    if (_10)
    {
        discard_fragment();
    }
    out.m_0 = sample_helper(t0, s0, gl_FragCoord.xy);
    return out;
}
'''
        out_h, kh = dmsh_rewrite.discard_unify(src_helper)
        self.assertEqual(kh, 1)
        self.assertLess(out_h.index('sample_helper(t0, s0, gl_FragCoord.xy)'), out_h.index('discard_fragment();'))

        # Explicit LOD level(0.0) does NOT trigger single-discard deferral
        src_explicit = src_helper.replace('return t.sample(s, uv);', 'return t.sample(s, uv, level(0.0));')
        self.assertEqual(dmsh_rewrite.discard_unify(src_explicit), (src_explicit, 0))

        # simd_is_helper_thread() stops deferral across the barrier
        src_barrier = HEAD + '''struct main0_out
{
    float4 m_0 [[color(0)]];
};

fragment main0_out main0(texture2d<float> t0 [[texture(0)]], sampler s0 [[sampler(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    bool _10 = gl_FragCoord.x < 1.0;
    if (_10)
    {
        discard_fragment();
    }
    bool _20 = simd_is_helper_thread();
    out.m_0 = _20 ? float4(0.0) : t0.sample(s0, gl_FragCoord.xy);
    return out;
}
'''
        self.assertEqual(dmsh_rewrite.discard_unify(src_barrier), (src_barrier, 0))


class TestGeometryTrbData(unittest.TestCase):
    def test_multiple_decls_and_arbitrary_descriptor_set_prefix(self):
        src = HEAD + '''struct spvDescriptorSetBuffer2
{
    texture_buffer<float> trb_data [[id(0)]];
};

static inline float helper_read(texture_buffer<float> trb_data, uint idx)
{
    return trb_data.read(idx + 1u).x;
}

kernel void main0(constant spvDescriptorSetBuffer2& spvDescriptorSet2 [[buffer(2)]], device float* out [[buffer(0)]], uint tid [[thread_position_in_grid]])
{
    float a = spvDescriptorSet2.trb_data.read(tid).x;
    float b = helper_read(spvDescriptorSet2.trb_data, tid);
    out[tid] = a + b;
}
'''
        out = dmsh_geometry.topology_pointer(src)
        self.assertEqual(out.count('device const uint* trb_data'), 2)
        self.assertIn('as_type<float>(spvDescriptorSet2.trb_data[tid])', out)
        self.assertIn('as_type<float>(trb_data[idx + 1u])', out)
        self.assertNotIn('texture_buffer<float>', out)
        if HAS_METAL:
            rc, err = compile_metal_air(out)
            self.assertEqual(rc, 0, err)


class TestPcompQuadAndPsoOfflineKRows(unittest.TestCase):
    VS = HEAD + '''struct main0_out
{
    float4 m_1 [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_1 = float4(q, 0.0, 1.0);
    return out;
}
'''

    FS_QUAD = HEAD + '''struct spvDescriptorSetBuffer0
{
    int dummy [[id(0)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float4 m_1 [[user(locn0)]];
};

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])
{
    main0_out out = {};
    float x = quad_shuffle_xor(in.m_1.x, 1u);
    float y = quad_broadcast(in.m_1.y, 0u);
    float z = quad_shuffle(in.m_1.z, gl_SubgroupInvocationID & 3u);
    float w = ((gl_SubgroupInvocationID & 1u) != 0u) ? x : y;
    out.m_0 = float4(x, y, z, w);
    return out;
}
'''

    def test_pcomp_quad_shuffles_and_quad_lane_id(self):
        msl, meta = dmsh_pcomp.compose(self.VS, self.FS_QUAD)
        self.assertIn('dm_l & 3u', msl)
        self.assertTrue(meta.get('quad_lane'))
        if HAS_METAL:
            rc, err = compile_metal_air(msl)
            self.assertEqual(rc, 0, err)
        for bad in (
            self.FS_QUAD.replace('gl_SubgroupInvocationID & 3u', 'gl_SubgroupInvocationID & 31u'),
            self.FS_QUAD.replace('gl_SubgroupInvocationID & 3u', 'gl_SubgroupInvocationID & ~3u'),
            self.FS_QUAD.replace('gl_SubgroupInvocationID & 3u', 'gl_SubgroupInvocationID'),
            self.FS_QUAD.replace('quad_shuffle_xor(in.m_1.x, 1u)', 'simd_sum(in.m_1.x)'),
            self.FS_QUAD.replace('quad_shuffle_xor(in.m_1.x, 1u)', 'quad_sum(in.m_1.x)'),
        ):
            with self.assertRaises(ValueError):
                dmsh_pcomp.compose(self.VS, bad)

    def test_pso_offline_k_row_unspecialized_dm_pc(self):
        with tempfile.TemporaryDirectory(prefix='w63_pso_') as d:
            root = Path(d)
            man = root / 'pso_manifest.tsv'
            man.write_text('C\t1111111111111111_b\nK\taaaaaaaaaaaaaaaa\tbbbbbbbbbbbbbbbb\n', encoding='utf-8')
            shaders = pso_offline.read_computes([], [str(man)])
            self.assertEqual(shaders, ['1111111111111111_b', 'aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbb_pc'])
            if not HAS_METAL:
                return
            lib_dir = root / 'b-testchain'
            lib_dir.mkdir()
            pc_src = HEAD + '''constant bool dm_border_off [[function_constant(216)]];
kernel void dm_pc(device uint* out [[buffer(0)]], uint tid [[thread_position_in_grid]])
{
    bool off = is_function_constant_defined(dm_border_off) && dm_border_off;
    out[tid] = off ? 1u : 2u;
}
'''
            build_metallib(pc_src, lib_dir / 'aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbb_pc.metallib', sdk='iphoneos')
            pipes, left = pso_offline.plan_compute(lib_dir, 'testchain', ['aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbb_pc'])
            self.assertEqual(pipes, [('aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbb_pc', 'dm_pc')])
            self.assertEqual(sum(left.values()), 0)
            cfg = pso_offline.script(lib_dir, [], pipes)
            cdescs = cfg['pipeline_descriptors']['compute_pipeline_descriptors']
            self.assertEqual(len(cdescs), 1)
            self.assertEqual(cdescs[0]['compute_function_descriptor'], 'fnd:aaaaaaaaaaaaaaaa_bbbbbbbbbbbbbbbb_pc.dm_pc.off0')
            specs = cfg['function_descriptors']['specialized_function_descriptors']
            self.assertEqual(specs[0]['constant_values'], [])
            js = root / 'pc.mtl4-json'
            arc = root / 'pc.mtl4a'
            pso_offline.write_script(js, cfg)
            r = subprocess.run(
                ['xcrun', '-sdk', 'iphoneos', 'metal-tt', '-arch', 'applegpu_g18p',
                 '-ios-version-min', '27.2', str(js), '-o', str(arc)],
                capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertGreater(arc.stat().st_size, 0)


if __name__ == '__main__':
    unittest.main()
