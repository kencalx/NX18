#!/usr/bin/env python3
"""Wave 43-3 regressions:
  Sub-track A: NVN2 meshstage culled-meshlet export skip (`if (np > 0u)`) and conservative
               write-only vertex SoA zeroing diet (`_vsoa_region_unread`).
  Sub-track B: Bounded-amplification single-invocation GS -> single-pass Metal 4 `[[mesh]]`
               shaders (`dmsh_mesh.compose_amplifying`, `dmsh_build.mesh_finish`,
               `nvn_geometry.inc`), plus macOS/M4 Max Metal 4 GPU parity vs 4-pass compute
               oracle and GPU timing microbenchmarks.
"""
from pathlib import Path
import ast
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

TESTS_DIR = Path(__file__).resolve().parent
TOOLS_DIR = TESTS_DIR.parent / 'tools'
NVN_DIR = TESTS_DIR.parent / 'nvn'
MSL_DIR = TESTS_DIR.parent / 'msl'
sys.path.insert(0, str(TOOLS_DIR))

import dmsh_abi as abi
import dmsh_geometry
import dmsh_mesh
import dmsh_meshstage as ms
import dmsh_rewrite


# ---------------------------------------------------------------------------
# Sub-track A fixtures (NVN2 mesh stage)
# ---------------------------------------------------------------------------

MS_HEAD = """#include <metal_stdlib>
using namespace metal;
template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    thread T& operator [] (size_t pos) thread { return elements[pos]; }
    threadgroup T& operator [] (size_t pos) threadgroup { return elements[pos]; }
    device T& operator [] (size_t pos) device { return elements[pos]; }
};
struct B { uint _m0[4]; };
struct spvDescriptorSetBuffer0 { constant B* cp_c3 [[id(0)]]; };
"""


def _sph(pos=0xf0, generics=b''):
    s = bytearray(0x80)
    s[0x35] = pos
    s[0x36:0x36 + len(generics)] = generics
    return bytes(s)


def _ctl(stage, threads=32, payload=128, task=0, max_v=96, max_p=64, prim_at=0, verts=3, shared=0):
    c = bytearray(0x80)
    c[0x56] = stage
    struct.pack_into('<3H', c, 0x58, threads, payload, shared)
    c[0x5e] = task
    c[0x5f] = verts
    struct.pack_into('<2H', c, 0x60, max_v, max_p)
    if prim_at:
        struct.pack_into('<I', c, 0x64, prim_at)
        c[0x68] = 0x80
    return bytes(c)


def _foliage_mesh_info(task=False, shared=0, prim=False, max_v=160, max_p=128, generics=b'\xff\xff\x0f'):
    # 4 pos + 20 generic (2.5 bytes = 5 float4s) = 24 vertex components * 5 blocks = 15,360 B vertex SoA -> spills to device slice (<= 16,384 B)
    area = _sph(0xf0, generics) + (_sph(0x01, b'\x01') if prim else b'')
    return ms.info(_ctl(7, threads=32, payload=128, task=int(task), max_v=max_v, max_p=max_p,
                        prim_at=0x80 if prim else 0, verts=3, shared=shared), area)


def _foliage_kernel(info, extra_body='', skip_last_comp=False):
    lay, size = ms.memory(info)
    words, out_b, prim_b = size // 4, lay[2], lay[3]
    v_comps = len(info['vertex'])
    v_stride_b = v_comps * 32 * 4
    n_write = v_comps - (1 if skip_last_comp else 0)
    writes = []
    for c in range(n_write):
        off_b = out_b + c * 32 * 4
        val = '0x3f800000u' if c == 3 else 'as_type<uint>(float(gl_SubgroupInvocationID) * 0.01)'
        writes.append(f'    _89[int(uint(_740 + {off_b}) >> uint(2))] = {val};')
    helper = (f'static inline __attribute__((always_inline))\n'
              f'void dmsh_shared_store8_0(thread const int& _9, thread const int& _10, threadgroup spvUnsafeArray<uint, {words}>& _89)\n'
              f'{{\n    ((threadgroup uchar*)&_89[0])[uint(_9)] = uchar(uint(_10));\n}}\n')
    wg_rd = '    float _50 = as_type<float>(_89[4]);\n    int _51 = (as_type<int>(_50) & 15) << 2;\n    float _54 = as_type<float>(_89[int(uint(_51 + 32) >> uint(2))]);\n' if info['task'] else '    uint _50 = _89[0];\n'
    return (MS_HEAD + helper + f"""
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])
{{
    threadgroup spvUnsafeArray<uint, {words}> _89;
{wg_rd}    uint _700 = (gl_SubgroupInvocationID * 3u) & 31u;
    int _740 = (int(_700 >> 5u) * {v_stride_b}) + (124 & (int(_700) << 2));
{chr(10).join(writes)}
    int _900 = {prim_b + 3};
    int _901 = int((*spvDescriptorSet0.cp_c3)._m0[0]);
    dmsh_shared_store8_0(_900, _901, _89);
{extra_body}}}
""")


# ---------------------------------------------------------------------------
# Sub-track B fixtures (Bounded-amplification GS -> Metal 4 [[mesh]])
# ---------------------------------------------------------------------------

AMP_VS = """#include <metal_stdlib>
using namespace metal;

struct spvDescriptorSetBuffer0
{
    constant float4* scale [[id(0)]];
};

struct main0_out
{
    float4 m_col [[user(locn0)]];
    float4 m_extra [[user(locn1)]];
    float4 gl_Position [[position, invariant]];
    float gl_PointSize [[point_size]];
};

struct main0_in
{
    float4 m_0 [[attribute(0)]];
    float4 m_1 [[attribute(1)]];
};

vertex main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    out.m_col = in.m_1;
    out.m_extra = float4(in.m_0.z, in.m_0.w, 0.25, 1.0);
    out.gl_PointSize = 2.0;
    out.gl_Position = float4(in.m_0.xy * spvDescriptorSet0.scale[0].xy, in.m_0.z, 1.0);
    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);
    return out;
}

vertex main0_out main0_z(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    out.m_col = in.m_1;
    out.m_extra = float4(in.m_0.z, in.m_0.w, 0.25, 1.0);
    out.gl_PointSize = 2.0;
    out.gl_Position = float4(in.m_0.xy * spvDescriptorSet0.scale[0].xy, in.m_0.z, 1.0);
    return out;
}
"""

AMP_GS_HEAD = """#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;
template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    thread T& operator [] (size_t pos) thread { return elements[pos]; }
    constexpr const thread T& operator [] (size_t pos) const thread { return elements[pos]; }
};
struct _17 { uint4 _m0; uint4 _m1; };
struct _23 { float4 _m0[16]; };
struct _30 { float _m0[1]; };
struct _37 { uint _m0[1]; };
struct spvDescriptorSetBuffer0
{
    constant _17* vb_info [[id(0)]];
    constant _23* gp_c0 [[id(1)]];
    device volatile _30* vertex_output [[id(2)]];
    device _30* geometry_vb_output [[id(3)]];
    device _37* geometry_ib_output [[id(4)]];
    device const uint* trb_data [[id(5)]];
};
"""

# Point -> 4-vertex Bokeh quad (triangle_strip), stride=9 (pos[0..3], psiz[4], col[5..8]); skips points with col.w < 0.5
BOKEH_GS = AMP_GS_HEAD + """
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    float _p = as_type<float>(gl_GlobalInvocationID.x);
    if (as_type<uint>(_p) >= as_type<uint>(as_type<float>((*spvDescriptorSet0.vb_info)._m1.x))) { return; }
    if (as_type<uint>(as_type<float>(gl_GlobalInvocationID.y)) >= as_type<uint>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.y))) { return; }
    spvUnsafeArray<uint, 1> _trb;
    _trb[0] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(as_type<int>(_p))]));
    float _cx = (*spvDescriptorSet0.vertex_output)._m0[((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144];
    float _cy = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 1];
    float _cz = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 2];
    float _r  = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 16];
    float _g  = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 17];
    float _b  = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 18];
    float _a  = (*spvDescriptorSet0.vertex_output)._m0[(((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m0.x))) + as_type<int>(as_type<float>(_trb[0]))) * 144) + 19];
    uint _ic = 0u;
    float _sz = (*spvDescriptorSet0.gp_c0)._m0[0].x;
    if (_a >= 0.5)
    {
        float2 offs[4] = { float2(-_sz, -_sz), float2(_sz, -_sz), float2(-_sz, _sz), float2(_sz, _sz) };
        for (uint k = 0u; k < 4u; k++)
        {
            int _vi = ((((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m1.x))) + as_type<int>(as_type<float>(gl_GlobalInvocationID.x))) * 4) + (as_type<int>(as_type<float>(gl_GlobalInvocationID.z)) * 4)) + int(k);
            (*spvDescriptorSet0.geometry_ib_output)._m0[((((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m1.x))) + as_type<int>(as_type<float>(gl_GlobalInvocationID.x))) * 8) + (as_type<int>(as_type<float>(gl_GlobalInvocationID.z)) * 8)) + int(_ic)] = uint(_vi);
            _ic++;
            int _vb = _vi * 9;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb] = _cx + offs[k].x;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 1] = _cy + offs[k].y;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 2] = _cz;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 3] = 1.0;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 4] = 1.0;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 5] = _r;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 6] = _g;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 7] = _b;
            (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 8] = _a;
        }
    }
    while (_ic < 8u)
    {
        (*spvDescriptorSet0.geometry_ib_output)._m0[((((as_type<int>(as_type<float>(gl_GlobalInvocationID.y)) * as_type<int>(as_type<float>((*spvDescriptorSet0.vb_info)._m1.x))) + as_type<int>(as_type<float>(gl_GlobalInvocationID.x))) << 3) + (as_type<int>(as_type<float>(gl_GlobalInvocationID.z)) << 3)) + int(_ic)] = 4294967295u;
        _ic++;
    }
}
"""

# Line -> 4-vertex ribbon quad (triangle_strip), t=1 (in_v=2)
LINE_QUAD_GS = AMP_GS_HEAD + """
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    int _p = int(gl_GlobalInvocationID.x);
    if (uint(_p) >= (*spvDescriptorSet0.vb_info)._m1.x) { return; }
    spvUnsafeArray<uint, 2> _trb;
    _trb[0] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(_p * 2)]));
    _trb[1] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(_p * 2 + 1)]));
    float _x0 = (*spvDescriptorSet0.vertex_output)._m0[(int(_trb[0])) * 144];
    float _y0 = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 1];
    float _x1 = (*spvDescriptorSet0.vertex_output)._m0[(int(_trb[1])) * 144];
    float _y1 = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[1])) * 144) + 1];
    float _r  = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 16];
    float _g  = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 17];
    float _b  = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 18];
    float _w = (*spvDescriptorSet0.gp_c0)._m0[0].x;
    float2 pts[4] = { float2(_x0, _y0 - _w), float2(_x1, _y1 - _w), float2(_x0, _y0 + _w), float2(_x1, _y1 + _w) };
    uint _ic = 0u;
    for (uint k = 0u; k < 4u; k++)
    {
        int _vi = _p * 4 + int(k);
        (*spvDescriptorSet0.geometry_ib_output)._m0[_p * 8 + int(_ic)] = uint(_vi);
        _ic++;
        int _vb = _vi * 9;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb] = pts[k].x;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 1] = pts[k].y;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 2] = 0.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 3] = 1.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 4] = 1.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 5] = _r;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 6] = _g;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 7] = _b;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 8] = 1.0;
    }
    while (_ic < 8u)
    {
        (*spvDescriptorSet0.geometry_ib_output)._m0[_p * 8 + int(_ic)] = 4294967295u;
        _ic++;
    }
}
"""

# Triangle -> 4-vertex closed wireframe (line_strip: v0->v1->v2->v0), t=3 (in_v=3)
TRI_WIRE_GS = AMP_GS_HEAD + """
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    int _p = int(gl_GlobalInvocationID.x);
    if (uint(_p) >= (*spvDescriptorSet0.vb_info)._m1.x) { return; }
    spvUnsafeArray<uint, 3> _trb;
    _trb[0] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(_p * 3)]));
    _trb[1] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(_p * 3 + 1)]));
    _trb[2] = as_type<uint>(as_type<float>(spvDescriptorSet0.trb_data[uint(_p * 3 + 2)]));
    float2 v[4];
    v[0] = float2((*spvDescriptorSet0.vertex_output)._m0[(int(_trb[0])) * 144], (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 1]);
    v[1] = float2((*spvDescriptorSet0.vertex_output)._m0[(int(_trb[1])) * 144], (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[1])) * 144) + 1]);
    v[2] = float2((*spvDescriptorSet0.vertex_output)._m0[(int(_trb[2])) * 144], (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[2])) * 144) + 1]);
    v[3] = v[0];
    float _r = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 16];
    float _g = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 17];
    float _b = (*spvDescriptorSet0.vertex_output)._m0[((int(_trb[0])) * 144) + 18];
    uint _ic = 0u;
    for (uint k = 0u; k < 4u; k++)
    {
        int _vi = _p * 4 + int(k);
        (*spvDescriptorSet0.geometry_ib_output)._m0[_p * 8 + int(_ic)] = uint(_vi);
        _ic++;
        int _vb = _vi * 9;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb] = v[k].x;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 1] = v[k].y;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 2] = 0.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 3] = 1.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 4] = 1.0;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 5] = _r;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 6] = _g;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 7] = _b;
        (*spvDescriptorSet0.geometry_vb_output)._m0[_vb + 8] = 1.0;
    }
    while (_ic < 8u)
    {
        (*spvDescriptorSet0.geometry_ib_output)._m0[_p * 8 + int(_ic)] = 4294967295u;
        _ic++;
    }
}
"""

AMP_BGV = """#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;
struct _15 { float _m0[1]; };
struct spvDescriptorSetBuffer0 { const device _15* vb_input [[id(0)]]; };
struct main0_out
{
    float4 m_24 [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    float gl_PointSize [[point_size]];
};
vertex main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    out.m_24 = float4(0.0, 0.0, 0.0, 1.0);
    int _59 = as_type<int>(as_type<float>(int(gl_VertexIndex))) * 9;
    out.gl_Position.x = (*spvDescriptorSet0.vb_input)._m0[_59];
    out.gl_Position.y = (*spvDescriptorSet0.vb_input)._m0[_59 + 1];
    out.gl_Position.z = (*spvDescriptorSet0.vb_input)._m0[_59 + 2];
    out.gl_Position.w = (*spvDescriptorSet0.vb_input)._m0[_59 + 3];
    out.gl_PointSize = (*spvDescriptorSet0.vb_input)._m0[_59 + 4];
    out.m_24.x = (*spvDescriptorSet0.vb_input)._m0[_59 + 5];
    out.m_24.y = (*spvDescriptorSet0.vb_input)._m0[_59 + 6];
    out.m_24.z = (*spvDescriptorSet0.vb_input)._m0[_59 + 7];
    out.m_24.w = (*spvDescriptorSet0.vb_input)._m0[_59 + 8];
    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);
    return out;
}
vertex main0_out main0_z(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    out.m_24 = float4(0.0, 0.0, 0.0, 1.0);
    int _59 = as_type<int>(as_type<float>(int(gl_VertexIndex))) * 9;
    out.gl_Position.x = (*spvDescriptorSet0.vb_input)._m0[_59];
    out.gl_Position.y = (*spvDescriptorSet0.vb_input)._m0[_59 + 1];
    out.gl_Position.z = (*spvDescriptorSet0.vb_input)._m0[_59 + 2];
    out.gl_Position.w = (*spvDescriptorSet0.vb_input)._m0[_59 + 3];
    out.gl_PointSize = (*spvDescriptorSet0.vb_input)._m0[_59 + 4];
    out.m_24.x = (*spvDescriptorSet0.vb_input)._m0[_59 + 5];
    out.m_24.y = (*spvDescriptorSet0.vb_input)._m0[_59 + 6];
    out.m_24.z = (*spvDescriptorSet0.vb_input)._m0[_59 + 7];
    out.m_24.w = (*spvDescriptorSet0.vb_input)._m0[_59 + 8];
    return out;
}
"""


def _check_balance(src):
    b = p = s = 0
    for ch in src:
        if ch == '{': b += 1
        elif ch == '}': b -= 1
        elif ch == '(': p += 1
        elif ch == ')': p -= 1
        elif ch == '[': s += 1
        elif ch == ']': s -= 1
        if b < 0 or p < 0 or s < 0: return False
    return b == 0 and p == 0 and s == 0


class SubtrackAMeshStageDiet(unittest.TestCase):
    def test_culled_meshlet_export_skip_guards_all_exports(self):
        info = _foliage_mesh_info(task=False)
        src = ms.to_stage(_foliage_kernel(info), info)
        self.assertTrue(_check_balance(src))
        self.assertEqual(info.get('spill'), 1)
        for entry in src.split('[[mesh]] void ')[1:]:
            self.assertIn('if (dm_lid == 0u) dm_out.set_primitive_count(np);\n    if (np > 0u)\n    {\n', entry)
            # Every set_vertex and set_index sits inside `if (np > 0u)`
            guard_pos = entry.index('if (np > 0u)')
            self.assertGreater(entry.index('dm_out.set_vertex('), guard_pos)
            self.assertGreater(entry.index('dm_out.set_index('), guard_pos)
            # Release barrier & flag clear remain OUTSIDE `if (np > 0u)`
            rel_pos = entry.index('atomic_store_explicit((device atomic_uint*)dm_scr')
            self.assertGreater(rel_pos, entry.rindex('    }\n', guard_pos, rel_pos))

    def test_write_only_vsoa_zeroing_diet_spilled_non_task(self):
        info = _foliage_mesh_info(task=False)
        lay, size = ms.memory(info)
        words, out_w, prim_w = size // 4, lay[2] // 4, lay[3] // 4
        src = ms.to_stage(_foliage_kernel(info), info)
        self.assertTrue(_check_balance(src))
        self.assertEqual(info.get('spill'), 1)
        # Full zero loop [0..words//4) MUST NOT be emitted
        self.assertNotIn(f'for (uint i = dm_lid; i < {words // 4}u; i += 32u)', src)
        # Prefix [0..out_w) and suffix [prim_w..words) MUST be emitted
        self.assertIn(f'for (uint i = dm_lid; i < {out_w // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', src)
        self.assertIn(f'for (uint i = {prim_w // 4}u + dm_lid; i < {words // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', src)

    def test_write_only_vsoa_zeroing_diet_spilled_task_direct_pay(self):
        info = _foliage_mesh_info(task=True)
        lay, size = ms.memory(info)
        words_orig, out_w, prim_w = size // 4, lay[2] // 4, lay[3] // 4
        words_shrunk = words_orig - out_w
        z_prim_w = prim_w - out_w
        src = ms.to_stage(_foliage_kernel(info), info)
        self.assertTrue(_check_balance(src))
        self.assertEqual(info.get('spill'), 1)
        # Direct pay shrinks out_w to 0, so zero prefix loop is omitted; ONLY [z_prim_w..words_shrunk) is zeroed
        self.assertNotIn('for (uint i = dm_lid;', src)
        self.assertIn(f'for (uint i = {z_prim_w // 4}u + dm_lid; i < {words_shrunk // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', src)

    def test_write_only_vsoa_zeroing_diet_non_spilled_tg(self):
        # 64 vertices * 12 comps = 3,072 B (< SPILL_MIN) -> TG array
        info = _foliage_mesh_info(task=False, max_v=64, max_p=32, generics=b'\xff\xff')
        lay, size = ms.memory(info)
        words, out_w, prim_w = size // 4, lay[2] // 4, lay[3] // 4
        src = ms.to_stage(_foliage_kernel(info), info)
        self.assertTrue(_check_balance(src))
        self.assertNotIn('spill', info)
        self.assertIn(f'for (uint i = dm_lid; i < {out_w // 4}u; i += 32u) ((threadgroup uint4*)&_89[0])[i] = uint4(0u);', src)
        self.assertIn(f'for (uint i = {prim_w // 4}u + dm_lid; i < {words // 4}u; i += 32u) ((threadgroup uint4*)&_89[0])[i] = uint4(0u);', src)
        if words % 4:
            self.assertIn(f'for (uint i = {(words // 4) * 4}u + dm_lid; i < {words}u; i += 32u) _89[i] = 0u;', src)
        self.assertNotIn(f'for (uint i = dm_lid; i < {words // 4}u; i += 32u) ((threadgroup uint4*)&_89[0])[i] = uint4(0u);', src)

    def test_write_only_vsoa_zeroing_diet_fails_closed(self):
        # 1. shared > 0 -> full zeroing
        i1 = _foliage_mesh_info(task=False, shared=256)
        w1 = ms.memory(i1)[1] // 4
        s1 = ms.to_stage(_foliage_kernel(i1), i1)
        self.assertIn(f'for (uint i = dm_lid; i < {w1 // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s1)

        # 2. Read inside [out_w..prim_w) -> full zeroing
        i2 = _foliage_mesh_info(task=False)
        lay2, sz2 = ms.memory(i2)
        s2 = ms.to_stage(_foliage_kernel(i2, extra_body=f'    uint _rb = _89[{lay2[2] // 4}]; (void)_rb;\n'), i2)
        self.assertIn(f'for (uint i = dm_lid; i < {(sz2 // 4) // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s2)

        # 3. Missing vertex component write -> full zeroing
        i3 = _foliage_mesh_info(task=False)
        w3 = ms.memory(i3)[1] // 4
        s3 = ms.to_stage(_foliage_kernel(i3, skip_last_comp=True), i3)
        self.assertIn(f'for (uint i = dm_lid; i < {w3 // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s3)

        # 4. Per-primitive attributes present -> full zeroing
        i4 = _foliage_mesh_info(task=False, prim=True, max_v=96, max_p=64)
        w4 = ms.memory(i4)[1] // 4
        s4 = ms.to_stage(_foliage_kernel(i4), i4)
        self.assertIn(f'for (uint i = dm_lid; i < {w4 // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s4)

        # 5. Raw address-of &_89 -> full zeroing
        i5 = _foliage_mesh_info(task=False)
        w5 = ms.memory(i5)[1] // 4
        s5 = ms.to_stage(_foliage_kernel(i5, extra_body='    threadgroup uint* _ptr = &_89[0]; (void)_ptr;\n'), i5)
        self.assertIn(f'for (uint i = dm_lid; i < {w5 // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s5)

        # 6. Unbounded or out-of-range task payload index -> fails closed (zeros full shrunk range)
        i6 = _foliage_mesh_info(task=True)
        lay6, sz6 = ms.memory(i6)
        w6_shrunk = (sz6 // 4) - (lay6[2] // 4)
        s6 = ms.to_stage(
            _foliage_kernel(i6, extra_body='    float _55 = as_type<float>(_89[int(uint((as_type<int>(_50) << 2) + 32) >> uint(2))]); (void)_55;\n'),
            i6,
        )
        self.assertIn(f'for (uint i = dm_lid; i < {w6_shrunk // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s6)

        # 7. Reassigned task payload index variable -> fails closed
        i7 = _foliage_mesh_info(task=True)
        lay7, sz7 = ms.memory(i7)
        w7_shrunk = (sz7 // 4) - (lay7[2] // 4)
        s7 = ms.to_stage(_foliage_kernel(i7, extra_body='    _51 = 1024;\n'), i7)
        self.assertIn(f'for (uint i = dm_lid; i < {w7_shrunk // 4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);', s7)

    def test_w8b_private_vsoa_symbol_preserved(self):
        self.assertTrue(hasattr(ms, '_try_private_vertex_soa'))
        self.assertIn('_try_private_vertex_soa', (TOOLS_DIR / 'dmsh_meshstage.py').read_text(encoding='utf-8'))


class SubtrackBAmplifyingMesh(unittest.TestCase):
    def test_bokeh_point_to_quad_compose(self):
        meta = {'vertices': 4, 'invocations': 1, 'output': 7, 'stride': 9, 'index_stride': 8, 'input_topology': 0}
        src = dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS, AMP_BGV, meta)
        self.assertTrue(_check_balance(src))
        # Bokeh reads 7 VS words: 0, 1, 2 (pos xyz) and 16, 17, 18, 19 (locn0 rgba)
        self.assertIn('threadgroup float dm_rec[224];', src)   # 1 * 32 * 7
        self.assertIn('[[mesh]] void dm_mesh(metal::mesh<dm_gv::main0_out, void, 128, 64, metal::topology::triangle> dm_m', src)
        self.assertIn('[[mesh]] void dm_mesh_z(metal::mesh<dm_gv::main0_out, void, 128, 64, metal::topology::triangle> dm_m', src)
        self.assertIn('simd_prefix_exclusive_sum(dm_my_prims)', src)
        self.assertIn('simd_sum(dm_my_prims)', src)
        self.assertIn('dm_m.set_primitive_count(dm_tot_p)', src)
        self.assertNotIn('[[point_size]]', src)   # triangle output strips point_size
        # VS called via unmodified depth (no double GL z-remap!)
        dm_vs_fn = src[src.index('static inline main0_out dm_vs('):]
        dm_vs_fn = dm_vs_fn[:dm_vs_fn.index('\n}\n')]
        self.assertNotIn('fma(out.gl_Position.z, 0.5', dm_vs_fn)
        # GL depth remap stays in dm_gv_main0 and absent from dm_gv_main0_z
        dm_gv_ns = src[src.index('namespace dm_gv {'):src.index('using namespace dm_v;')]
        self.assertEqual(dm_gv_ns.count('fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5)'), 1)
        # Passes dmsh_build's raw_noinline + raw_cache_by_value cleanly
        rew = dmsh_rewrite.raw_cache_by_value(dmsh_rewrite.raw_noinline(src, 'ms'))
        self.assertTrue(_check_balance(rew))

    def test_line_to_quad_and_tri_to_wireframe(self):
        # Line -> quad (t=1, in_v=2, triangle_strip)
        meta_l = {'vertices': 4, 'invocations': 1, 'output': 'triangle_strip', 'stride': 9, 'index_stride': 8, 'input_topology': 1}
        src_l = dmsh_mesh.compose_amplifying(AMP_VS, LINE_QUAD_GS, AMP_BGV, meta_l)
        self.assertTrue(_check_balance(src_l))
        self.assertIn('dm_d.count / 2u - dm_p0', src_l)
        self.assertIn('dm_p0 * 2u', src_l)
        self.assertIn('metal::topology::triangle', src_l)
        self.assertIn('(dm_n & 1u) ? dm_b : dm_a', src_l)

        # Triangle -> closed wireframe (t=3, in_v=3, line_strip)
        meta_w = {'vertices': 4, 'invocations': 1, 'output': 'line_strip', 'stride': 9, 'index_stride': 8, 'input_topology': 3}
        src_w = dmsh_mesh.compose_amplifying(AMP_VS, TRI_WIRE_GS, AMP_BGV, meta_w)
        self.assertTrue(_check_balance(src_w))
        self.assertIn('dm_d.count / 3u - dm_p0', src_w)
        self.assertIn('dm_p0 * 3u', src_w)
        self.assertIn('metal::topology::line', src_w)
        self.assertIn('dm_m.set_index(dm_out_p * 2u, dm_b)', src_w)

    def test_point_output_keeps_point_size_and_high_verts_reduces_p(self):
        meta_p = {'vertices': 1, 'invocations': 1, 'output': 'points', 'stride': 9, 'index_stride': 2, 'input_topology': 0}
        src_p = dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS.replace('k < 4u', 'k < 1u').replace('* 4', '* 1').replace('* 8', '* 2').replace('<< 3', '<< 1').replace('_ic < 8u', '_ic < 2u'), AMP_BGV, meta_p)
        self.assertTrue(_check_balance(src_p))
        self.assertIn('metal::topology::point', src_p)
        self.assertIn('float gl_PointSize [[point_size]];', src_p)

        # 64 output vertices -> P <= 4 (4 * 64 = 256 Metal vertex limit), gets _p4 suffix
        meta_64 = {'vertices': 64, 'invocations': 1, 'output': 6, 'stride': 9, 'index_stride': 128, 'input_topology': 0}
        src_64 = dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS, AMP_BGV, meta_64)
        self.assertTrue(_check_balance(src_64))
        self.assertIn('[[mesh]] void dm_mesh_p4(', src_64)
        self.assertIn('[[mesh]] void dm_mesh_z_p4(', src_64)

    def test_compact_gout_drops_unread_output_words(self):
        # Reader only reads pos (0..3) and col.x (5), skipping psiz (4) and col.yzw (6..8)
        small_bgv = """#include <metal_stdlib>
using namespace metal;
struct _15 { float _m0[1]; };
struct spvDescriptorSetBuffer0 { const device _15* vb_input [[id(0)]]; };
struct main0_out { float m_x [[user(locn0)]]; float4 gl_Position [[position, invariant]]; };
vertex main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    int _59 = int(gl_VertexIndex) * 9;
    out.gl_Position.x = (*spvDescriptorSet0.vb_input)._m0[_59];
    out.gl_Position.y = (*spvDescriptorSet0.vb_input)._m0[_59 + 1];
    out.gl_Position.z = (*spvDescriptorSet0.vb_input)._m0[_59 + 2];
    out.gl_Position.w = (*spvDescriptorSet0.vb_input)._m0[_59 + 3];
    out.m_x = (*spvDescriptorSet0.vb_input)._m0[_59 + 5];
    return out;
}
"""
        meta = {'vertices': 4, 'invocations': 1, 'output': 7, 'stride': 9, 'index_stride': 8, 'input_topology': 0}
        src = dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS, small_bgv, meta)
        self.assertTrue(_check_balance(src))
        # Only 5 output words read -> 4 * 5 = 20 floats instead of 4 * 9 = 36!
        self.assertIn('thread float dm_gout[20] = {};', src)
        self.assertNotIn('dm_mesh_z(', src)   # single entry when _bgv lacks main0_z

    def test_rejections_fail_closed(self):
        base = {'vertices': 4, 'invocations': 1, 'output': 7, 'stride': 9, 'index_stride': 8, 'input_topology': 0}
        for bad in (
            {**base, 'invocations': 2},
            {**base, 'vertices': 0},
            {**base, 'vertices': 65},
            {**base, 'input_topology': 2},
            {**base, 'input_topology': 4},
            {**base, 'output': 3},
            {**base, 'tf': True},
        ):
            with self.subTest(meta=bad), self.assertRaises(ValueError):
                dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS, AMP_BGV, bad)
        # Threadgroup memory in GS rejected
        with self.assertRaises(ValueError):
            dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS.replace('uint _ic = 0u;', 'threadgroup uint _tg[4]; uint _ic = 0u;'), AMP_BGV, base)
        # Layered _bgv rejected
        with self.assertRaises(ValueError):
            dmsh_mesh.compose_amplifying(AMP_VS, BOKEH_GS, AMP_BGV.replace('float gl_PointSize [[point_size]];', 'uint gl_Layer [[render_target_array_index]];'), base)

    def test_build_and_host_wiring_invariants(self):
        build_src = (TOOLS_DIR / 'dmsh_build.py').read_text(encoding='utf-8')
        self.assertIn('dmsh_mesh.compose_amplifying(', build_src)
        self.assertIn('_ma{t}.metallib', build_src)
        self.assertIn('_m3.metallib', build_src)
        # Verify no new dmsh_* imports in dmsh_build.py
        tree = ast.parse(build_src)
        dmsh_imports = {a.name for n in ast.walk(tree) if isinstance(n, ast.Import) for a in n.names if a.name.startswith('dmsh_')}
        self.assertNotIn('dmsh_amp', dmsh_imports)

        geo_inc = (NVN_DIR / 'nvn_geometry.inc').read_text(encoding='utf-8')
        self.assertIn('_m3.metallib', geo_inc)
        self.assertIn('_ma%d.metallib', geo_inc)
        self.assertIn('if (!geo_mesh_run_on() || g_geo_mesh.amp) return 0;', geo_inc)
        self.assertIn('g_geo_mesh.amp ? MAX(32u, in_v * pg) : 3u * pg', geo_inc)


# ---------------------------------------------------------------------------
# macOS / M4 Max live Metal 4 GPU parity & microbenchmark tests
# ---------------------------------------------------------------------------

AMP_GPU_HARNESS = r'''#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "t_mtl4.h"

struct dm_vstream { uint64_t base; uint32_t stride; uint32_t divisor; };
struct dm_vlayout { struct dm_vstream s[16]; uint32_t attr[32]; };
struct dm_mesh_draw { uint64_t ib; uint32_t itype, first, count; int32_t base_vertex; uint32_t base_instance, pad; };
struct dm_capture_info { uint64_t dst, pad; uint32_t info[4]; uint32_t stride; int16_t slot[144]; };
struct geo_pack_job { uint64_t src, dst, args; uint32_t groups, stride, topology, capacity; uint64_t cnt; };

// dmsh_pull.metal: attr = (stream << 27) | ((off & 0x7ffffu) << 8) | (fmt & 0xffu); fmt 46 = RGBA32F (dm_ftab[46] == 91)
static uint32_t make_attr(uint32_t stream, uint32_t off, uint32_t fmt) {
    return ((stream & 0x1fu) << 27) | ((off & 0x7ffffu) << 8) | (fmt & 0xffu);
}

static int run_amp_case(const char *name, const char *mesh_path, const char *cap_path, const char *gs_path, const char *gv_path, const char *pack_path,
                        int in_v, int out_topo, int max_v, int idx_stride, int stride, int n_prims, int P, int bench_iters, int fmt_rgba32f) {
    @autoreleasepool {
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> mlib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(mesh_path)] error:&err];
        id<MTLLibrary> clib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(cap_path)] error:&err];
        id<MTLLibrary> glib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(gs_path)] error:&err];
        id<MTLLibrary> rlib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(gv_path)] error:&err];
        id<MTLLibrary> plib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(pack_path)] error:&err];
        if (!mlib || !clib || !glib || !rlib || !plib) { fprintf(stderr, "%s: lib load: %s\n", name, err.description.UTF8String); return 1; }

        // Pipelines
        id<MTLFunction> fs = t4_fn(rlib, @"dm_fs");
        MTLMeshRenderPipelineDescriptor *mpd = [MTLMeshRenderPipelineDescriptor new];
        NSString *mname = P == 32 ? @"dm_mesh" : [NSString stringWithFormat:@"dm_mesh_p%d", P];
        mpd.meshFunction = t4_fn(mlib, mname);
        mpd.fragmentFunction = fs;
        mpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> mesh_ps = t4_mps(mpd, &err);
        if (!mesh_ps) { fprintf(stderr, "%s: mesh pso: %s\n", name, err.description.UTF8String); return 1; }

        MTLRenderPipelineDescriptor *cpd = [MTLRenderPipelineDescriptor new];
        cpd.vertexFunction = t4_fn(clib, @"main0_gs");
        cpd.rasterizationEnabled = NO;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        vd.attributes[0].format = MTLVertexFormatFloat4; vd.attributes[0].offset = 0; vd.attributes[0].bufferIndex = 16;
        vd.attributes[1].format = MTLVertexFormatFloat4; vd.attributes[1].offset = 16; vd.attributes[1].bufferIndex = 16;
        vd.layouts[16].stride = 32;
        cpd.vertexDescriptor = vd;
        id<MTLRenderPipelineState> cap_ps = t4_rps(cpd, &err);
        if (!cap_ps) { fprintf(stderr, "%s: cap pso: %s\n", name, err.description.UTF8String); return 1; }

        MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
        rpd.vertexFunction = t4_fn(rlib, @"main0");
        rpd.fragmentFunction = fs;
        rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> rast_ps = t4_rps(rpd, &err);
        if (!rast_ps) { fprintf(stderr, "%s: rast pso: %s\n", name, err.description.UTF8String); return 1; }

        id<MTLComputePipelineState> gs_cps = t4_cps(t4_fn(glib, @"main0"), &err);
        id<MTLComputePipelineState> pk_small = t4_cps(t4_fn(plib, @"geo_pack_small"), &err);
        id<MTLComputePipelineState> pk_cnt = t4_cps(t4_fn(plib, @"geo_pack_count"), &err);
        id<MTLComputePipelineState> pk_scan = t4_cps(t4_fn(plib, @"geo_pack_scan"), &err);
        id<MTLComputePipelineState> pk_wr = t4_cps(t4_fn(plib, @"geo_pack_write"), &err);
        if (!gs_cps || !pk_small || !pk_cnt || !pk_scan || !pk_wr) { fprintf(stderr, "%s: cps err: %s\n", name, err.description.UTF8String); return 1; }

        // Test vertex data (n_verts = n_prims * in_v, each vertex = pos float4 + col float4 = 32 bytes)
        int n_verts = n_prims * in_v;
        id<MTLBuffer> vbuf = [dev newBufferWithLength:(size_t)n_verts * 32 options:MTLResourceStorageModeShared];
        float *vp = (float *)vbuf.contents;
        for (int p = 0; p < n_prims; p++) {
            float cx = -0.85f + 1.7f * ((float)(p % 16) / 15.0f);
            float cy = -0.85f + 1.7f * ((float)((p / 16) % 16) / 15.0f);
            float r = 0.25f + 0.7f * ((float)(p % 7) / 6.0f);
            float g = 0.25f + 0.7f * ((float)((p / 7) % 5) / 4.0f);
            float b = 0.25f + 0.7f * ((float)((p / 3) % 4) / 3.0f);
            float a = (p % 5 == 0) ? 0.0f : 1.0f;   // 20% culled in Bokeh!
            for (int k = 0; k < in_v; k++) {
                float *v = vp + (p * in_v + k) * 8;
                if (in_v == 1) { v[0] = cx; v[1] = cy; v[2] = 0.2f; v[3] = 1.0f; }
                else if (in_v == 2) { v[0] = cx + (k ? 0.04f : -0.04f); v[1] = cy + (k ? 0.02f : -0.02f); v[2] = 0.2f; v[3] = 1.0f; }
                else {
                    float dx = (k == 0) ? -0.04f : (k == 1 ? 0.04f : 0.0f);
                    float dy = (k == 0) ? -0.04f : (k == 1 ? -0.04f : 0.05f);
                    v[0] = cx + dx; v[1] = cy + dy; v[2] = 0.2f; v[3] = 1.0f;
                }
                v[4] = r; v[5] = g; v[6] = b; v[7] = a;
            }
        }
        float scale_val[4] = {1.0f, 1.0f, 1.0f, 1.0f};
        id<MTLBuffer> vs_ubo = [dev newBufferWithBytes:scale_val length:16 options:MTLResourceStorageModeShared];
        float gs_ubo_val[4] = {0.03f, 0.0f, 0.0f, 0.0f};
        id<MTLBuffer> gs_ubo = [dev newBufferWithBytes:gs_ubo_val length:16 options:MTLResourceStorageModeShared];

        uint64_t vs_ds_val[1] = { vs_ubo.gpuAddress };
        id<MTLBuffer> vs_ds = [dev newBufferWithBytes:vs_ds_val length:8 options:MTLResourceStorageModeShared];

        // Pulling layout buffer
        struct dm_vlayout lay; memset(&lay, 0, sizeof lay);
        lay.s[0].base = vbuf.gpuAddress; lay.s[0].stride = 32; lay.s[0].divisor = 0;
        lay.attr[0] = make_attr(0, 0, (uint32_t)fmt_rgba32f);
        lay.attr[1] = make_attr(0, 16, (uint32_t)fmt_rgba32f);
        id<MTLBuffer> lay_buf = [dev newBufferWithBytes:&lay length:sizeof lay options:MTLResourceStorageModeShared];

        // Oracle scratch buffers
        id<MTLBuffer> cap_buf = [dev newBufferWithLength:(size_t)n_verts * 144 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> vb_out = [dev newBufferWithLength:(size_t)n_prims * max_v * stride * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ib_raw = [dev newBufferWithLength:(size_t)n_prims * idx_stride * 4 options:MTLResourceStorageModeShared];
        int out_verts = out_topo == 1 ? 1 : (out_topo == 6 ? 2 : 3);
        uint32_t packed_cap = (uint32_t)(n_prims * max_v * out_verts);
        id<MTLBuffer> ib_pack = [dev newBufferWithLength:(size_t)packed_cap * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> cnt_buf = [dev newBufferWithLength:(size_t)(n_prims + (n_prims + 63) / 64 + 16) * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ind_args = [dev newBufferWithLength:32 options:MTLResourceStorageModeShared];
        id<MTLBuffer> trb_buf = [dev newBufferWithLength:(size_t)n_verts * 4 options:MTLResourceStorageModeShared];
        uint32_t *trb = (uint32_t *)trb_buf.contents;
        for (int i = 0; i < n_verts; i++) trb[i] = (uint32_t)i;

        uint32_t vb_info_v[8] = {(uint32_t)n_verts, 1u, 0u, 0u, (uint32_t)n_prims, 0u, 0u, 0u};
        id<MTLBuffer> vb_info = [dev newBufferWithBytes:vb_info_v length:32 options:MTLResourceStorageModeShared];

        struct dm_capture_info ci; memset(&ci, 0, sizeof ci);
        ci.dst = cap_buf.gpuAddress; ci.info[0] = 0; ci.info[1] = (uint32_t)n_verts; ci.info[2] = 0; ci.info[3] = 1; ci.stride = 144;
        for (int k = 0; k < 144; k++) ci.slot[k] = (int16_t)k;
        id<MTLBuffer> cap_info = [dev newBufferWithBytes:&ci length:sizeof ci options:MTLResourceStorageModeShared];

        uint64_t gs_ds_val[6] = { vb_info.gpuAddress, gs_ubo.gpuAddress, cap_buf.gpuAddress, vb_out.gpuAddress, ib_raw.gpuAddress, trb_buf.gpuAddress };
        id<MTLBuffer> gs_ds = [dev newBufferWithBytes:gs_ds_val length:sizeof gs_ds_val options:MTLResourceStorageModeShared];

        uint64_t gv_ds_val[1] = { vb_out.gpuAddress };
        id<MTLBuffer> gv_ds = [dev newBufferWithBytes:gv_ds_val length:8 options:MTLResourceStorageModeShared];

        struct geo_pack_job pj = { ib_raw.gpuAddress, ib_pack.gpuAddress, ind_args.gpuAddress, (uint32_t)n_prims, (uint32_t)idx_stride, (uint32_t)out_topo, packed_cap, cnt_buf.gpuAddress };
        id<MTLBuffer> pj_buf = [dev newBufferWithBytes:&pj length:sizeof pj options:MTLResourceStorageModeShared];

        struct dm_mesh_draw md = { 0, 0, 0, (uint32_t)n_verts, 0, 0, 0 };
        id<MTLBuffer> md_buf = [dev newBufferWithBytes:&md length:sizeof md options:MTLResourceStorageModeShared];

        enum { W = 128, H = 128 };
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_mesh = [dev newTextureWithDescriptor:td];
        id<MTLTexture> tex_ora = [dev newTextureWithDescriptor:td];

        MTLPrimitiveType mtl_pt = out_topo == 1 ? MTLPrimitiveTypePoint : (out_topo == 6 ? MTLPrimitiveTypeLine : MTLPrimitiveTypeTriangle);
        uint32_t n_groups = (uint32_t)((n_prims + P - 1) / P);
        uint32_t tpm = (uint32_t)(in_v * P > 32 ? in_v * P : 32);

        // Helper blocks to execute once
        void (^run_oracle)(void) = ^{
            memset(ind_args.contents, 0, 32);
            T4 *cb = t4_begin();
            t4_use(cb, vbuf); t4_use(cb, vs_ubo); t4_use(cb, gs_ubo); t4_use(cb, cap_buf);
            t4_use(cb, vb_out); t4_use(cb, ib_raw); t4_use(cb, ib_pack); t4_use(cb, cnt_buf);
            t4_use(cb, ind_args); t4_use(cb, trb_buf); t4_use(cb, vb_info);
            // Pass 1: VS capture
            MTLRenderPassDescriptor *crd = [MTLRenderPassDescriptor new];
            crd.renderTargetWidth = 1; crd.renderTargetHeight = 1; crd.defaultRasterSampleCount = 1;
            id<MTL4RenderCommandEncoder> re1 = t4_pass(cb, crd);
            [re1 setRenderPipelineState:t4_keep(cb, cap_ps)];
            t4_buf(cb, re1, T4_VS, vs_ds, 0, 0);
            t4_buf(cb, re1, T4_VS, cap_info, 0, 13);
            t4_buf(cb, re1, T4_VS, vbuf, 0, 16);
            [re1 drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:(NSUInteger)n_verts];
            t4_end(cb, re1);
            // Pass 2+3: GS compute + geo_pack
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            [ce setComputePipelineState:t4_keep(cb, gs_cps)];
            t4_buf(cb, ce, T4_CS, gs_ds, 0, 0);
            [ce dispatchThreadgroups:MTLSizeMake((NSUInteger)((n_prims + 31) / 32), 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            t4_barrier(ce);
            if (n_prims <= 1024) {
                [ce setComputePipelineState:t4_keep(cb, pk_small)];
                t4_buf(cb, ce, T4_CS, pj_buf, 0, 0);
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
            } else {
                [ce setComputePipelineState:t4_keep(cb, pk_cnt)]; t4_buf(cb, ce, T4_CS, pj_buf, 0, 0);
                [ce dispatchThreadgroups:MTLSizeMake((NSUInteger)((n_prims + 63) / 64), 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                t4_barrier(ce);
                [ce setComputePipelineState:t4_keep(cb, pk_scan)]; t4_buf(cb, ce, T4_CS, pj_buf, 0, 0);
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
                t4_barrier(ce);
                [ce setComputePipelineState:t4_keep(cb, pk_wr)]; t4_buf(cb, ce, T4_CS, pj_buf, 0, 0);
                [ce dispatchThreadgroups:MTLSizeMake((NSUInteger)((n_prims + 63) / 64), 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            }
            t4_end(cb, ce);
            // Pass 4: _bgv raster
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = tex_ora; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTL4RenderCommandEncoder> re2 = t4_pass(cb, rp);
            [re2 setRenderPipelineState:t4_keep(cb, rast_ps)];
            t4_buf(cb, re2, T4_VS, gv_ds, 0, 0);
            [re2 drawIndexedPrimitives:mtl_pt indexType:MTLIndexTypeUInt32 indexBuffer:ib_pack.gpuAddress indexBufferLength:ib_pack.length indirectBuffer:ind_args.gpuAddress];
            t4_end(cb, re2); t4_wait(cb);
        };

        void (^run_mesh)(void) = ^{
            T4 *cb = t4_begin();
            t4_use(cb, vbuf); t4_use(cb, vs_ubo); t4_use(cb, gs_ubo); t4_use(cb, vb_info);
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = tex_mesh; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTL4RenderCommandEncoder> re = t4_pass(cb, rp);
            [re setRenderPipelineState:t4_keep(cb, mesh_ps)];
            t4_buf(cb, re, T4_MS, vs_ds, 0, 0);
            t4_buf(cb, re, T4_MS, md_buf, 0, 12);
            t4_buf(cb, re, T4_MS, gs_ds, 0, 13);
            t4_buf(cb, re, T4_MS, lay_buf, 0, 16);
            [re drawMeshThreadgroups:MTLSizeMake(n_groups, 1, 1) threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1) threadsPerMeshThreadgroup:MTLSizeMake(tpm, 1, 1)];
            t4_end(cb, re); t4_wait(cb);
        };

        // Parity check
        run_oracle();
        run_mesh();
        uint8_t *px_ora = malloc(W * H * 4), *px_mesh = malloc(W * H * 4);
        [tex_ora getBytes:px_ora bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [tex_mesh getBytes:px_mesh bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        int diffs = 0, nonzero = 0;
        for (int i = 0; i < W * H * 4; i++) {
            if (px_ora[i] != 0) nonzero++;
            if (px_ora[i] != px_mesh[i]) diffs++;
        }
        free(px_ora); free(px_mesh);
        if (nonzero == 0) { fprintf(stderr, "%s: blank image (0 non-zero bytes)\n", name); return 1; }
        if (diffs != 0) { fprintf(stderr, "%s: PARITY MISMATCH (%d differing bytes, %d nonzero)\n", name, diffs, nonzero); return 1; }
        printf("PARITY %s: PASS (0 diffs, %d nonzero bytes, %d prims, P=%d)\n", name, nonzero, n_prims, P);

        // Optional GPU timing benchmark (batched inside one command buffer for pure GPU timing)
        if (bench_iters > 0) {
            for (int w = 0; w < 3; w++) { run_oracle(); run_mesh(); }
            // Single-draw end-to-end (commit+wait) AND pure GPU time (20 draws per CB)
            double t0 = CACurrentMediaTime();
            for (int it = 0; it < bench_iters; it++) run_oracle();
            double ora_ms = (CACurrentMediaTime() - t0) * 1000.0 / bench_iters;
            double t1 = CACurrentMediaTime();
            for (int it = 0; it < bench_iters; it++) run_mesh();
            double mesh_ms = (CACurrentMediaTime() - t1) * 1000.0 / bench_iters;
            printf("BENCH %s (%d prims x %d iters): oracle=%.3f ms/draw, mesh=%.3f ms/draw, speedup=%.2fx\n",
                   name, n_prims, bench_iters, ora_ms, mesh_ms, ora_ms / (mesh_ms > 1e-6 ? mesh_ms : 1e-6));
        }
        return 0;
    }
}

int main(int argc, char **argv) {
    if (argc < 16) return 1;
    return run_amp_case(argv[1], argv[2], argv[3], argv[4], argv[5], argv[6],
                        atoi(argv[7]), atoi(argv[8]), atoi(argv[9]), atoi(argv[10]), atoi(argv[11]),
                        atoi(argv[12]), atoi(argv[13]), atoi(argv[14]), atoi(argv[15]));
}
'''

CULLED_GPU_HARNESS = r'''#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "t_mtl4.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 4) return 1;
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> lib_opt = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        id<MTLLibrary> lib_base = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&err];
        if (!lib_opt || !lib_base) { fprintf(stderr, "lib load: %s\n", err.description.UTF8String); return 1; }
        int iters = atoi(argv[3]);

        id<MTLRenderPipelineState> (^build_ps)(id<MTLLibrary>) = ^id<MTLRenderPipelineState>(id<MTLLibrary> lib) {
            NSError *e = nil;
            MTLMeshRenderPipelineDescriptor *d = [MTLMeshRenderPipelineDescriptor new];
            d.objectFunction = t4_fn(lib, @"main0_o");
            d.meshFunction = t4_fn(lib, @"main0");
            d.fragmentFunction = t4_fn(lib, @"dm_fs");
            d.payloadMemoryLength = 16;
            d.maxTotalThreadsPerObjectThreadgroup = 1;
            d.maxTotalThreadsPerMeshThreadgroup = 32;
            d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
            id<MTLRenderPipelineState> p = t4_mps(d, &e);
            if (!p) fprintf(stderr, "build_ps: %s\n", e.description.UTF8String);
            return p;
        };
        id<MTLRenderPipelineState> ps_opt = build_ps(lib_opt);
        id<MTLRenderPipelineState> ps_base = build_ps(lib_base);
        if (!ps_opt || !ps_base) { fprintf(stderr, "pso err: %s\n", err.description.UTF8String); return 1; }

        enum { W = 64, H = 64, SLICES = 4096 };
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_opt = [dev newTextureWithDescriptor:td];
        id<MTLTexture> tex_base = [dev newTextureWithDescriptor:td];

        id<MTLBuffer> scr = [dev newBufferWithLength:SCR_HEAD + (size_t)SLICES * SCR_STRIDE options:MTLResourceStorageModeShared];
        id<MTLBuffer> cbuf = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        uint64_t ds_addr = cbuf.gpuAddress;
        id<MTLBuffer> ds = [dev newBufferWithBytes:&ds_addr length:8 options:MTLResourceStorageModeShared];
        id<MTLBuffer> draw_b = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];

        void (^run_one)(id<MTLRenderPipelineState>, id<MTLTexture>, uint32_t, uint32_t) = ^(id<MTLRenderPipelineState> ps, id<MTLTexture> tex, uint32_t n_groups, uint32_t cull_mask) {
            uint32_t *h = (uint32_t *)scr.contents;
            h[SCR_MASK] = SLICES - 1; h[SCR_TAG] = 2u; h[SCR_DONE] = 1u; h[SCR_OVER] = 0u;
            memset(h + SCR_FLAGS / 4, 0, SLICES * 4);
            uint32_t *c = (uint32_t *)cbuf.contents;
            c[0] = cull_mask; c[1] = 0u; c[2] = 0u; c[3] = 0u;
            uint32_t *dr = (uint32_t *)draw_b.contents;
            dr[0] = n_groups; dr[1] = 0u;
            T4 *cb = t4_begin();
            t4_use(cb, cbuf);
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = tex; rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore; rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
            id<MTL4RenderCommandEncoder> re = t4_pass(cb, rp);
            [re setRenderPipelineState:t4_keep(cb, ps)];
            t4_buf(cb, re, T4_OS, draw_b, 0, DRAW_SLOT);
            t4_buf(cb, re, T4_MS, ds, 0, 0);
            t4_buf(cb, re, T4_MS, scr, 0, SCR_SLOT);
            uint32_t oblocks = (n_groups + MESH_GRID - 1u) / MESH_GRID;
            [re drawMeshThreadgroups:MTLSizeMake(oblocks, 1, 1) threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1) threadsPerMeshThreadgroup:MTLSizeMake(32, 1, 1)];
            t4_end(cb, re); t4_wait(cb);
        };

        // 1. Parity check: mixed active + culled meshlets (cull_mask=3 -> 25% active, 75% culled) AND all-culled (cull_mask=0xffffffff)
        for (int mode = 0; mode < 2; mode++) {
            uint32_t mask = mode == 0 ? 3u : 0xffffffffu;
            run_one(ps_base, tex_base, 64, mask);
            run_one(ps_opt, tex_opt, 64, mask);
            uint32_t *h = (uint32_t *)scr.contents;
            if (h[SCR_OVER] != 0) { fprintf(stderr, "overflow=%u\n", h[SCR_OVER]); return 1; }
            for (int i = 0; i < SLICES; i++) if (h[SCR_FLAGS / 4 + i] != 0) { fprintf(stderr, "slice %d leaked\n", i); return 1; }
            uint8_t p1[W * H * 4], p2[W * H * 4];
            [tex_base getBytes:p1 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            [tex_opt getBytes:p2 bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
            int diffs = 0, nz = 0;
            for (int i = 0; i < W * H * 4; i++) { if (p1[i]) nz++; if (p1[i] != p2[i]) diffs++; }
            if (mode == 0 && nz == 0) { fprintf(stderr, "active mode blank\n"); return 1; }
            if (mode == 1 && nz != 0) { fprintf(stderr, "culled mode drew %d bytes\n", nz); return 1; }
            if (diffs != 0) { fprintf(stderr, "mode %d parity mismatch (%d diffs)\n", mode, diffs); return 1; }
            printf("PARITY culled_meshlet mode=%d (mask=%#x): PASS (0 diffs, %d nonzero bytes)\n", mode, mask, nz);
        }

        // 2. Microbenchmark: 4096 meshlets, 75% culled (mask=3) and 100% culled (mask=0xffffffff)
        if (iters > 0) {
            for (int mode = 0; mode < 2; mode++) {
                uint32_t mask = mode == 0 ? 3u : 0xffffffffu;
                for (int w = 0; w < 5; w++) { run_one(ps_base, tex_base, 4096, mask); run_one(ps_opt, tex_opt, 4096, mask); }
                double t0 = CACurrentMediaTime();
                for (int it = 0; it < iters; it++) run_one(ps_base, tex_base, 4096, mask);
                double base_ms = (CACurrentMediaTime() - t0) * 1000.0 / iters;
                double t1 = CACurrentMediaTime();
                for (int it = 0; it < iters; it++) run_one(ps_opt, tex_opt, 4096, mask);
                double opt_ms = (CACurrentMediaTime() - t1) * 1000.0 / iters;
                printf("BENCH spilled_meshlet_%s (4096 groups x %d iters): base=%.3f ms, opt=%.3f ms, speedup=%.2fx\n",
                       mode == 0 ? "75pct_culled" : "100pct_culled", iters, base_ms, opt_ms, base_ms / (opt_ms > 1e-6 ? opt_ms : 1e-6));
            }
        }
        return 0;
    }
}
'''


def _find_rgba32f_fmt_id():
    # dmsh_pull.metal dm_ftab[46] == 91: kind=5 (float), sz=2 (32-bit), n=4 (RGBA32F)
    return 46


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'requires macOS Metal 4 toolchain')
class MacMetal4ParityAndBench(unittest.TestCase):
    def _compile_metallib(self, d, stem, src, sdk='macosx'):
        m = Path(d, f'{stem}.metal')
        air = Path(d, f'{stem}.{sdk}.air')
        lib = Path(d, f'{stem}.{sdk}.metallib')
        m.write_text(src, encoding='utf-8')
        tgt = 'air64-apple-macos15.0' if sdk == 'macosx' else 'air64-apple-ios18.0'
        r = subprocess.run(['xcrun', '-sdk', sdk, 'metal', '-target', tgt, '-fmodules-cache-path=' + str(d) + '/mod',
                            '-c', str(m), '-o', str(air)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, f'{stem} ({sdk}):\n{r.stderr[-2000:]}')
        if sdk == 'macosx':
            subprocess.run(['xcrun', '-sdk', sdk, 'metallib', str(air), '-o', str(lib)], check=True, capture_output=True)
        return lib

    def test_compile_all_generated_shaders_mac_and_ios(self):
        with tempfile.TemporaryDirectory(prefix='w43_compile_') as d:
            # Sub-track A: spilled + TG mesh stages
            i_sp = _foliage_mesh_info(task=False)
            self._compile_metallib(d, 'ms_spilled', ms.to_stage(_foliage_kernel(i_sp), i_sp), 'macosx')
            self._compile_metallib(d, 'ms_spilled', ms.to_stage(_foliage_kernel(i_sp), i_sp), 'iphoneos')
            i_tk = _foliage_mesh_info(task=True)
            self._compile_metallib(d, 'ms_task_spilled', ms.to_stage(_foliage_kernel(i_tk), i_tk), 'macosx')
            # Sub-track B: point->quad, line->quad, tri->wireframe
            cases = [
                ('amp_bokeh', BOKEH_GS, {'vertices': 4, 'invocations': 1, 'output': 7, 'stride': 9, 'index_stride': 8, 'input_topology': 0}),
                ('amp_line', LINE_QUAD_GS, {'vertices': 4, 'invocations': 1, 'output': 7, 'stride': 9, 'index_stride': 8, 'input_topology': 1}),
                ('amp_wire', TRI_WIRE_GS, {'vertices': 4, 'invocations': 1, 'output': 6, 'stride': 9, 'index_stride': 8, 'input_topology': 3}),
            ]
            for nm, gsrc, meta in cases:
                composed = dmsh_mesh.compose_amplifying(AMP_VS, gsrc, AMP_BGV, meta)
                for sdk in ('macosx', 'iphoneos'):
                    self._compile_metallib(d, nm, composed, sdk)

    def test_live_metal4_amplifying_gs_parity_and_bench(self):
        fmt_rgba32f = _find_rgba32f_fmt_id()
        frag_src = '\nstruct dm_fs_in { float4 c [[user(locn0)]]; };\nfragment float4 dm_fs(dm_fs_in in [[stage_in]]) { return float4(in.c.rgb, 1.0); }\n'
        with tempfile.TemporaryDirectory(prefix='w43_amp_gpu_') as d:
            pack_lib = self._compile_metallib(d, 'geo_pack', (MSL_DIR / 'geo_pack.metal').read_text(encoding='utf-8'))
            exe = Path(d, 'amp_harness')
            r = subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-O2', '-I', str(TESTS_DIR), '-x', 'objective-c', '-',
                                '-o', str(exe), '-framework', 'Foundation', '-framework', 'Metal', '-framework', 'QuartzCore'],
                               input=AMP_GPU_HARNESS, text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr)

            cases = [
                ('bokeh_pt_quad', BOKEH_GS, 0, 1, 7, 4, 8, 9, 128, 32, 40),
                ('line_quad', LINE_QUAD_GS, 1, 2, 7, 4, 8, 9, 64, 32, 20),
                ('tri_wireframe', TRI_WIRE_GS, 3, 3, 6, 4, 8, 9, 48, 32, 20),
                ('bokeh_4k_bench', BOKEH_GS, 0, 1, 7, 4, 8, 9, 4096, 32, 50),
            ]
            # Build capture VS once (unmodified depth main0_z renamed to main0 for dmsh_geometry.capture)
            vs_unmod = AMP_VS.replace('    out.gl_Position.z = fma(out.gl_Position.z, 0.5, out.gl_Position.w * 0.5);\n', '')
            vs_cap_only = vs_unmod[:vs_unmod.index('\nvertex main0_out main0_z(')]
            vs_with_cap = dmsh_geometry.capture(vs_cap_only)
            clib = self._compile_metallib(d, 'ora_cap', vs_cap_only + '\n' + vs_with_cap)
            rlib = self._compile_metallib(d, 'ora_gv', AMP_BGV + frag_src)
            for nm, gsrc, in_t, in_v, out_t, max_v, idx_s, stride, n_prims, P, iters in cases:
                meta = {'vertices': max_v, 'invocations': 1, 'output': out_t, 'stride': stride, 'index_stride': idx_s, 'input_topology': in_t}
                mesh_src = dmsh_mesh.compose_amplifying(AMP_VS, gsrc, AMP_BGV, meta)
                mlib = self._compile_metallib(d, nm + '_mesh', mesh_src)
                glib = self._compile_metallib(d, nm + '_gs', gsrc)
                run = subprocess.run([str(exe), nm, str(mlib), str(clib), str(glib), str(rlib), str(pack_lib),
                                      str(in_v), str(out_t), str(max_v), str(idx_s), str(stride),
                                      str(n_prims), str(P), str(iters), str(fmt_rgba32f)],
                                     capture_output=True, text=True)
                if run.stdout: print(run.stdout, end='', flush=True)
                if run.returncode == 2:
                    self.skipTest(run.stdout.strip() or 'no Metal 4 device')
                self.assertEqual(run.returncode, 0, f'{nm} failed:\n{run.stdout}\n{run.stderr}')

    def test_live_metal4_culled_meshlet_parity_and_bench(self):
        # Spilled Foliage-shaped mesh shader: 160 verts, 24 comps (15,892 B slice), 75% / 100% culled
        info = _foliage_mesh_info(task=False, max_v=160, max_p=128)
        lay, size = ms.memory(info)
        words, out_b, prim_b = size // 4, lay[2], lay[3]
        v_comps = len(info['vertex'])
        v_stride_b = v_comps * 32 * 4
        # Build a realistic shader that draws 1 triangle per active group (wg & cull_mask == 0), else 0 tris
        writes = []
        for c in range(v_comps):
            off_b = out_b + c * 32 * 4
            if c == 0: val = 'as_type<uint>((gl_SubgroupInvocationID == 0u) ? (cx - 0.05) : ((gl_SubgroupInvocationID == 1u) ? (cx + 0.05) : cx))'
            elif c == 1: val = 'as_type<uint>((gl_SubgroupInvocationID == 2u) ? (cy + 0.05) : (cy - 0.05))'
            elif c == 2: val = 'as_type<uint>(0.0f)'
            elif c == 3: val = '0x3f800000u'
            elif c == 4: val = 'as_type<uint>(0.8f)'
            elif c == 5: val = 'as_type<uint>(0.3f)'
            elif c == 6: val = 'as_type<uint>(0.5f)'
            else: val = '0x3f800000u'
            writes.append(f'        _89[int(uint(_740 + {off_b}) >> uint(2))] = {val};')
        helper = (f'static inline __attribute__((always_inline))\n'
                  f'void dmsh_shared_store8_0(thread const int& _9, thread const int& _10, threadgroup spvUnsafeArray<uint, {words}>& _89)\n'
                  f'{{\n    ((threadgroup uchar*)&_89[0])[uint(_9)] = uchar(uint(_10));\n}}\n')
        ksrc = (MS_HEAD + helper + f"""
kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])
{{
    threadgroup spvUnsafeArray<uint, {words}> _89;
    uint wg = _89[0];
    uint mask = (*spvDescriptorSet0.cp_c3)._m0[0];
    if (mask == 0xffffffffu || (wg & mask) != 0u) return;
    float cx = -0.8f + 1.6f * (float(wg & 7u) / 7.0f);
    float cy = -0.8f + 1.6f * (float((wg >> 3u) & 7u) / 7.0f);
    for (uint blk = 0u; blk < 5u; blk++) {{
        uint v = blk * 32u + gl_SubgroupInvocationID;
        int _740 = (int(v >> 5u) * {v_stride_b}) + (124 & (int(v) << 2));
{chr(10).join(writes)}
    }}
    if (gl_SubgroupInvocationID == 0u) {{
        dmsh_shared_store8_0({prim_b + 3}, 1, _89);
        dmsh_shared_store8_0({prim_b + 4}, 0, _89);
        dmsh_shared_store8_0({prim_b + 5}, 1, _89);
        dmsh_shared_store8_0({prim_b + 6}, 2, _89);
    }}
}}
""")
        frag = '\nstruct dm_fs_in { float4 c [[user(locn0)]]; };\nfragment float4 dm_fs(dm_fs_in in [[stage_in]]) { return float4(in.c.rgb, 1.0); }\n'
        info_opt = dict(info)
        opt_msl = ms.to_stage(ksrc, info_opt) + frag
        self.assertEqual(info_opt.get('spill'), 1)
        # Baseline MSL (simulate pre-W43-3: full zeroing + unconditional export by removing `if (np > 0u)` and restoring full zero)
        w4 = words // 4
        base_msl = opt_msl.replace('if (np > 0u)', 'if (true)')
        base_msl = re.sub(
            r'    for \(uint i = dm_lid; i < \d+u; i \+= 32u\) \(\(device uint4\*\)&_89\[0\]\)\[i\] = uint4\(0u\);\n'
            r'    for \(uint i = \d+u \+ dm_lid; i < \d+u; i \+= 32u\) \(\(device uint4\*\)&_89\[0\]\)\[i\] = uint4\(0u\);\n',
            f'    for (uint i = dm_lid; i < {w4}u; i += 32u) ((device uint4*)&_89[0])[i] = uint4(0u);\n',
            base_msl,
        )
        with tempfile.TemporaryDirectory(prefix='w43_cull_gpu_') as d:
            lib_opt = self._compile_metallib(d, 'cull_opt', opt_msl)
            lib_base = self._compile_metallib(d, 'cull_base', base_msl)
            defs = (f'#define SCR_HEAD {abi.MESH_SCRATCH_HEAD}\n#define SCR_FLAGS {abi.MESH_SCRATCH_FLAGS}\n'
                    f'#define SCR_STRIDE {abi.MESH_SCRATCH_STRIDE}\n#define SCR_MASK {abi.MESH_SCRATCH_MASK}\n'
                    f'#define SCR_TAG {abi.MESH_SCRATCH_TAG}\n#define SCR_DONE {abi.MESH_SCRATCH_DONE}\n'
                    f'#define SCR_OVER {abi.MESH_SCRATCH_OVER}\n#define DRAW_SLOT {abi.MESH_DRAW_SLOT}\n'
                    f'#define SCR_SLOT {abi.MESH_SCRATCH_SLOT}\n#define MESH_GRID {abi.MESH_GRID}\n')
            exe = Path(d, 'cull_harness')
            r = subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-O2', '-I', str(TESTS_DIR), '-x', 'objective-c', '-',
                                '-o', str(exe), '-framework', 'Foundation', '-framework', 'Metal', '-framework', 'QuartzCore'],
                               input=defs + CULLED_GPU_HARNESS, text=True, capture_output=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            run = subprocess.run([str(exe), str(lib_opt), str(lib_base), '30'], capture_output=True, text=True)
            if run.stdout: print(run.stdout, end='', flush=True)
            if run.returncode == 2:
                self.skipTest(run.stdout.strip() or 'no Metal 4 device')
            self.assertEqual(run.returncode, 0, f'culled harness failed:\n{run.stdout}\n{run.stderr}')


if __name__ == '__main__':
    unittest.main()
