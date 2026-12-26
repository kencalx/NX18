"""Wave 62 Track 1 (W62-1): Dedicated dmsh guest shader compiler wave tests.

Covers:
  - Native SHFL.{IDX,UP,DOWN,BFLY} lowering in dmsh_rewrite.shfl_native (including
    vertex stage guard, bitcast cleanup, constant-mask lowering, dead helper/spvSubgroupShuffle
    stripping, dmsh_metalwa KK9 interop, and real Metal 4 GPU parity on Maxwell + Ampere).
  - Native FSWZADD constant-swizzle folding in dmsh_rewrite.fswzadd_fold (uniform,
    X/Y 1-bit select, general 4-lane 2-level select, dead temp stripping, 0.0*Inf NaN fix,
    and real Metal 4 GPU parity).
  - Dead spvGather*ConstOffsets and constant int2[4] array stripping in dmsh_rewrite.gather_offsets.
  - Widened in-tile [[color(n)]] fetch in dmsh_fetch.fold (LOD 0 / bias / gradient2d,
    integer pixel .read(uint2(gl_FragCoord.xy)[, 0]) -> frag_pix, separate texture+sampler
    reg >= 128, single-assignment gl_FragCoord.xy alias tracking, 8-MRT + [[depth(...)]]
    preservation, and real macosx + iphoneos Metal compile verification).
  - pso_offline._cut_cache pooling across batches/GPUs and MeshPipe clustering by m.mesh[0].
  - DMSH_CHAIN consistency between dmsh_chain.py and dm/gfx/nvn/dmsh_chain.h.
"""
import array
import ast
import importlib
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
GFX_TOOLS = REPO / 'dm' / 'gfx' / 'tools'
GFX_TESTS = REPO / 'dm' / 'gfx' / 'tests'
sys.path.insert(0, str(GFX_TOOLS))
sys.path.insert(0, str(GFX_TESTS))

import dmsh_abi as abi          # noqa: E402
import dmsh_chain               # noqa: E402
import dmsh_fetch               # noqa: E402
import dmsh_geometry            # noqa: E402
import dmsh_metalwa             # noqa: E402
import dmsh_rewrite             # noqa: E402
import dmsh_side                # noqa: E402
import pso_offline              # noqa: E402

MAC_METAL = next(
    ast.literal_eval(n.value)
    for n in ast.parse((GFX_TOOLS / 'dmsh_build.py').read_text(encoding='utf-8')).body
    if isinstance(n, ast.Assign) and getattr(n.targets[0], 'id', None) == 'MAC_METAL'
)
XLATE_BIN = GFX_TOOLS / 'dmsh_xlate_bin' / 'dmsh_xlate'
HAS_MAC_METAL = sys.platform == 'darwin' and shutil.which('xcrun') is not None
HAS_GPU_CHAIN = HAS_MAC_METAL and XLATE_BIN.is_file() and Path(dmsh_chain.SPIRV_CROSS).is_file()


SPV_SHFL_HEAD = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T>
inline T spvSubgroupShuffle(T value, ushort lane)
{
    return simd_shuffle(value, lane);
}

template<>
inline bool spvSubgroupShuffle(bool value, ushort lane)
{
    return !!simd_shuffle((ushort)value, lane);
}

'''

SHFL_BFLY_HELPER = '''static inline __attribute__((always_inline))
{ty} _31(thread const {ty}& _69, thread const int& _70, thread const int& _71, thread int& _72, thread uint& gl_SubgroupInvocationID)
{{
    int _79 = int(uint(_71) >> uint(8));
    int _81 = _79 & 31;
    int _84 = as_type<int>(as_type<float>(gl_SubgroupInvocationID));
    int _89 = _84 ^ (_70 & 31);
    bool _92 = uint(_89) <= uint(((_71 & 31) & (~_81)) | (_84 & _81));
    _72 = _92 ? (-1) : 0;
    return _92 ? spvSubgroupShuffle(_69, uint(_89 & 31)) : _69;
}}

'''

SHFL_IDX_HELPER = '''static inline __attribute__((always_inline))
{ty} _32(thread const {ty}& _76, thread const int& _77, thread const int& _78, thread int& _79, thread uint& gl_SubgroupInvocationID)
{{
    int _87 = int(uint(_78) >> uint(8));
    int _89 = _87 & 31;
    int _93 = as_type<int>(as_type<float>(gl_SubgroupInvocationID)) & _89;
    int _99 = ((_77 & 31) & (~_89)) | _93;
    bool _102 = uint(_99) <= uint(((_78 & 31) & (~_89)) | _93);
    _79 = _102 ? (-1) : 0;
    return _102 ? spvSubgroupShuffle(_76, uint(_99 & 31)) : _76;
}}

'''

SHFL_UP_HELPER = '''static inline __attribute__((always_inline))
{ty} _33(thread const {ty}& _76, thread const int& _77, thread const int& _78, thread int& _79, thread uint& gl_SubgroupInvocationID)
{{
    int _87 = int(uint(_78) >> uint(8));
    int _89 = _87 & 31;
    int _92 = as_type<int>(as_type<float>(gl_SubgroupInvocationID));
    int _97 = _92 - (_77 & 31);
    bool _98 = _97 >= (((_78 & 31) & (~_89)) | (_92 & _89));
    _79 = _98 ? (-1) : 0;
    return _98 ? spvSubgroupShuffle(_76, uint(_97 & 31)) : _76;
}}

'''

SHFL_DOWN_HELPER = '''static inline __attribute__((always_inline))
{ty} _34(thread const {ty}& _76, thread const int& _77, thread const int& _78, thread int& _79, thread uint& gl_SubgroupInvocationID)
{{
    int _87 = int(uint(_78) >> uint(8));
    int _89 = _87 & 31;
    int _92 = as_type<int>(as_type<float>(gl_SubgroupInvocationID));
    int _97 = _92 + (_77 & 31);
    bool _100 = uint(_97) <= uint(((_78 & 31) & (~_89)) | (_92 & _89));
    _79 = _100 ? (-1) : 0;
    return _100 ? spvSubgroupShuffle(_76, uint(_97 & 31)) : _76;
}}

'''


def _build_shfl_program(arch, mode, imm_b, const_c):
    """Build Maxwell (sm50) or Ampere (sm86) compute shader executing SHFL with constant c (in R2 via MOV32I)."""
    if arch == 'sm86':
        def inst(hi, lo):
            return struct.pack('<QQ', lo, hi | 0x3f << 52)
        body = [
            (0x000e260000002100, 0x0000000000097919),                               # S2R R9, SR_TID.X
            (0x000fe20000000800, 0x00000000ff017984),                               # LDS R1, [RZ]
            (0x000fe20000000f00, (const_c << 32) | 0x00027802),                     # MOV R2, const_c
            (0x000fe20000000002, 0x7389 | 3 << 16 | 9 << 24 | 1 << 32 | mode << 58)
            if imm_b is None else
            (0x000fe20000000002, 0x7989 | 3 << 16 | 9 << 24 | imm_b << 53 | mode << 58),
            (0x000fc200040000ff, 0x00000001ff047807),                               # SEL R4, RZ, 1, !P0
            (0x000fe8000000c800, 0x0000080309007388),                               # STS [R9 * 16 + 8], R3
            (0x000fe8000000c800, 0x00000c0409007388),                               # STS [R9 * 16 + 12], R4
            (0x000fea0003800000, 0x000000000000794d),                               # EXIT
        ]
        return b''.join(inst(*i) for i in body)
    body = [
        0xf0c8000002170009,                                                         # S2R R9, SR_TID.X
        0x3848000000000000 | 7 << 16 | 8 | 9 << 8 | 4 << 20,                       # SHL R8, R9, 4
        0xef4c000000070000 | 1 | 255 << 8,                                          # LDS R1, [RZ]
        0x0100000000070002 | (const_c << 20),                                       # MOV32I R2, const_c
        (0xef10000000070000 | 3 | 9 << 8 | 1 << 20 | 2 << 39 | mode << 30)
        if imm_b is None else
        (0xef10000000070000 | 3 | 9 << 8 | imm_b << 20 | 2 << 39 | mode << 30 | 1 << 28),
        0x0100000000070005 | 1 << 20,                                               # MOV32I R5, 1
        0x5ca0000000070004 | 5 << 8 | 255 << 20,                                    # SEL R4, R5, RZ, P0
        0xef5c000000070003 | 8 << 8 | 8 << 20,                                      # STS [R8 + 8], R3
        0xef5c000000070004 | 8 << 8 | 12 << 20,                                     # STS [R8 + 12], R4
        0xe30000000007000f,                                                         # EXIT
    ]
    return b''.join(
        struct.pack('<4Q', 0x001f8000fc0007e0, *(tuple(body[i:i + 3]) + (0x50b0000000070f00,) * 2)[:3])
        for i in range(0, len(body), 3)
    )


def _build_fswzadd_program(pn):
    """Build Maxwell compute shader reading float R1=[0], R2=[4], FSWZADD R3, R1, R2, pn, STS [lane*16+8], R3."""
    body = [
        0xf0c8000002170009,                                                         # S2R R9, SR_TID.X
        0x3848000000000000 | 7 << 16 | 8 | 9 << 8 | 4 << 20,                       # SHL R8, R9, 4
        0xef4c000000070000 | 1 | 255 << 8,                                          # LDS R1, [RZ]
        0xef4c000000070000 | 2 | 255 << 8 | 4 << 20,                                # LDS R2, [RZ + 4]
        0x50f8000000070000 | 3 | 1 << 8 | 2 << 20 | (pn << 28),                     # FSWZADD R3, R1, R2, pn
        0xef5c000000070003 | 8 << 8 | 8 << 20,                                      # STS [R8 + 8], R3
        0xe30000000007000f,                                                         # EXIT
    ]
    return b''.join(
        struct.pack('<4Q', 0x001f8000fc0007e0, *(tuple(body[i:i + 3]) + (0x50b0000000070f00,) * 2)[:3])
        for i in range(0, len(body), 3)
    )


def _translate_cs(work, code, arch='sm50'):
    (work / 'k.bin').write_bytes(code)
    job = dict(
        key='k', stage='cs', arch=arch, code=str(work / 'k.bin'),
        tex={}, img={}, attr={}, fout={}, local=[32, 1, 1],
        debug=True, reduced=True, shared=512,
    )
    if arch == 'sm86':
        job['nvn2_cs'] = [0, 0, 3, 0x40, 0]
    (work / 'jobs.json').write_text(json.dumps([job]), encoding='utf-8')
    (work / 'k.spv').unlink(missing_ok=True)
    r = subprocess.run([str(XLATE_BIN), str(work / 'jobs.json'), str(work)], capture_output=True, text=True, check=True)
    assert (work / 'k.spv').exists(), r.stdout + r.stderr
    dmsh_geometry.flatten_sets(work / 'k.spv')
    r = subprocess.run([dmsh_chain.SPIRV_CROSS, *dmsh_chain.CROSS_MSL, str(work / 'k.spv')], capture_output=True, text=True, check=True)
    return r.stdout


class TestShflNative(unittest.TestCase):
    def test_vertex_stage_guard_blocks_all_simd_and_quad_intrinsics(self):
        src = (
            SPV_SHFL_HEAD
            + SHFL_BFLY_HELPER.format(ty='float')
            + 'struct main0_out { float4 gl_Position [[position]]; };\n'
            + 'vertex main0_out main0(uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])\n{\n'
            + '    main0_out out = {};\n'
            + '    float _10 = 1.0;\n'
            + '    int _11 = 1;\n'
            + '    int _12 = 31;\n'
            + '    int _13;\n'
            + '    float _14 = _31(_10, _11, _12, _13, gl_SubgroupInvocationID);\n'
            + '    out.gl_Position = float4(_14);\n'
            + '    return out;\n'
            + '}\n'
        )
        out, n = dmsh_rewrite.shfl_native(src)
        self.assertEqual(n, 0)
        self.assertEqual(out, src)
        self.assertNotIn('quad_shuffle_xor', out)
        self.assertNotIn('simd_shuffle_xor', out)

    def test_bfly_quad_and_full_warp_for_float_int_uint(self):
        for ty, lit in (('float', '1.0'), ('int', '7'), ('uint', '7u')):
            with self.subTest(ty=ty):
                src = (
                    SPV_SHFL_HEAD
                    + SHFL_BFLY_HELPER.format(ty=ty)
                    + 'kernel void main0(device int* o [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])\n{\n'
                    + f'    {ty} _10 = {lit};\n'
                    + '    int _11 = 1;\n'
                    + '    int _12 = 31;\n'
                    + '    int _13;\n'
                    + '    int _15 = 0x1c03;\n'
                    + '    int _16 = 2;\n'
                    + '    int _17 = o[0];\n'
                    + f'    {ty} _20 = _31(_10, _11, _12, _13, gl_SubgroupInvocationID);\n'
                    + f'    {ty} _21 = _31(_20, _16, _15, _13, gl_SubgroupInvocationID);\n'
                    + f'    {ty} _22 = _31(_21, _17, _12, _13, gl_SubgroupInvocationID);\n'
                    + '    o[1] = int(_22) + _13;\n'
                    + '}\n'
                )
                out, n = dmsh_rewrite.shfl_native(src)
                self.assertEqual(n, 3)
                self.assertIn('quad_shuffle_xor(v, b)', out)
                self.assertIn('simd_shuffle(v, ushort((lane ^ uint(idx)) & 31u))', out)
                self.assertIn('dm_simd_shfl_qbfly(_10, ushort(1u), _13)', out)
                self.assertIn('dm_simd_shfl_qbfly(_20, ushort(2u), _13)', out)
                self.assertIn('dm_simd_shfl_bfly(_21, _17, _13, gl_SubgroupInvocationID)', out)
                self.assertNotIn('({', out)
                self.assertNotIn('spvSubgroupShuffle', out)
                self.assertNotIn('_31(', out)
                # Idempotent
                out2, n2 = dmsh_rewrite.shfl_native(out)
                self.assertEqual((out2, n2), (out, 0))

    def test_idx_up_down_lowering_and_helper_stripping(self):
        src = (
            SPV_SHFL_HEAD
            + SHFL_IDX_HELPER.format(ty='int')
            + SHFL_UP_HELPER.format(ty='int')
            + SHFL_DOWN_HELPER.format(ty='int')
            + 'fragment float4 main0(uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])\n{\n'
            + '    int _10 = int(gl_SubgroupInvocationID);\n'
            + '    int _11 = 3;\n'
            + '    int _12 = 31;\n'
            + '    int _13 = 0;\n'
            + '    int _14;\n'
            + '    int _20 = _32(_10, _11, _12, _14, gl_SubgroupInvocationID);\n'
            + '    int _21 = _33(_20, _11, _13, _14, gl_SubgroupInvocationID);\n'
            + '    int _22 = _34(_21, _11, _12, _14, gl_SubgroupInvocationID);\n'
            + '    return float4(float(_22 + _14));\n'
            + '}\n'
        )
        out, n = dmsh_rewrite.shfl_native(src)
        self.assertEqual(n, 3)
        self.assertIn('dm_simd_shfl_idx(_10, _11, _14)', out)
        self.assertIn('dm_simd_shfl_up(_20, _11, _14, gl_SubgroupInvocationID)', out)
        self.assertIn('dm_simd_shfl_down(_21, _11, _14, gl_SubgroupInvocationID)', out)
        self.assertIn('simd_shuffle(v, ushort(uint(idx) & 31u))', out)
        self.assertIn('simd_shuffle(v, ushort(ok ? (lane - d) : lane))', out)
        self.assertIn('simd_shuffle(v, ushort(ok ? (lane + d) : lane))', out)
        self.assertNotIn('spvSubgroupShuffle', out)
        for fn in ('_32(', '_33(', '_34('):
            self.assertNotIn(fn, out)

    def test_dynamic_and_segmented_masks_preserve_helper_and_clean_bitcast(self):
        src = (
            SPV_SHFL_HEAD
            + SHFL_BFLY_HELPER.format(ty='int')
            + 'kernel void main0(device int* o [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])\n{\n'
            + '    int _10 = o[0];\n'
            + '    int _11 = o[1];\n'
            + '    int _12 = o[2];\n'
            + '    int _13;\n'
            + '    int _14 = 0x1807;\n'
            + '    int _20 = _31(_10, _11, _12, _13, gl_SubgroupInvocationID);\n'
            + '    int _21 = _31(_20, _11, _14, _13, gl_SubgroupInvocationID);\n'
            + '    o[3] = _21 + _13;\n'
            + '}\n'
        )
        out, n = dmsh_rewrite.shfl_native(src)
        self.assertEqual(n, 1)
        self.assertIn('int(gl_SubgroupInvocationID)', out)
        self.assertNotIn('as_type<int>(as_type<float>(gl_SubgroupInvocationID))', out)
        self.assertIn('_31(_10, _11, _12, _13, gl_SubgroupInvocationID)', out)
        self.assertIn('spvSubgroupShuffle(', out)

    def test_mesh_object_stages_and_metalwa_kk9_interop(self):
        src = (
            SPV_SHFL_HEAD
            + SHFL_BFLY_HELPER.format(ty='int')
            + '[[mesh]] void main0(device int* o [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])\n{\n'
            + '    int _10 = o[0];\n'
            + '    int _11 = 1;\n'
            + '    int _12 = 31;\n'
            + '    int _13;\n'
            + '    for (uint i = 0u; i < 4u; i++)\n    {\n'
            + '        if (_31(_10, _11, _12, _13, gl_SubgroupInvocationID) == 0)\n        {\n'
            + '            break;\n'
            + '        }\n'
            + '    }\n'
            + '}\n'
        )
        out, n = dmsh_rewrite.shfl_native(src)
        self.assertEqual(n, 1)
        self.assertIn('quad_shuffle_xor', out)
        wa, stats = dmsh_metalwa.apply(out, {9})
        self.assertEqual(stats[9], 1)
        self.assertIn('KK_WORKAROUND_9', wa)

    @unittest.skipUnless(HAS_GPU_CHAIN, 'requires macOS Xcode Metal toolchain + dmsh_xlate + spirv-cross')
    def test_gpu_parity_all_modes_and_out_of_range_edges(self):
        test_dmsh_shfl = importlib.import_module('test_dmsh_shfl')
        with tempfile.TemporaryDirectory(prefix='w62_shfl_') as tmp:
            work = Path(tmp)
            (work / 'run.m').write_text(test_dmsh_shfl.RUNNER, encoding='utf-8')
            subprocess.run(
                ['clang', '-fobjc-arc', '-O1', '-I', str(GFX_TESTS), str(work / 'run.m'),
                 '-framework', 'Metal', '-framework', 'Foundation', '-o', str(work / 'run')],
                check=True, capture_output=True,
            )
            probe = subprocess.run([str(work / 'run'), str(work / 'none.metallib'), str(work / 'none.bin')], capture_output=True, text=True, timeout=60)
            if probe.returncode == 2:
                self.skipTest(probe.stdout.strip())
            test_cases = [
                ('sm50', 0, None, 31, 'simd_shuffle('),
                ('sm50', 1, None, 0, 'simd_shuffle('),
                ('sm50', 2, None, 31, 'simd_shuffle('),
                ('sm50', 3, None, 31, 'simd_shuffle('),
                ('sm50', 3, 1, 31, 'quad_shuffle_xor('),
                ('sm50', 3, 2, 0x1c03, 'quad_shuffle_xor('),
                ('sm86', 0, None, 31, 'simd_shuffle('),
                ('sm86', 1, None, 0, 'simd_shuffle('),
                ('sm86', 2, None, 31, 'simd_shuffle('),
                ('sm86', 3, None, 31, 'simd_shuffle('),
                ('sm86', 3, 3, 0x1c03, 'quad_shuffle_xor('),
            ]
            for arch, mode, imm_b, const_c, want_intrinsic in test_cases:
                with self.subTest(arch=arch, mode=('IDX', 'UP', 'DOWN', 'BFLY')[mode], imm_b=imm_b, c=hex(const_c)):
                    msl = _translate_cs(work, _build_shfl_program(arch, mode, imm_b, const_c), arch=arch)
                    lowered, cnt = dmsh_rewrite.shfl_native(msl)
                    if not (want_intrinsic == 'quad_shuffle_xor(' and 'spvQuadSwap(' in msl):
                        self.assertGreaterEqual(cnt, 1, msl)
                    self.assertIn(want_intrinsic, lowered)
                    self.assertNotIn('spvSubgroupShuffle', lowered)
                    self.assertNotIn('as_type<int>(as_type<float>(gl_SubgroupInvocationID))', lowered)
                    (work / 'k.metal').write_text(test_dmsh_shfl.harness(lowered), encoding='utf-8')
                    subprocess.run([*MAC_METAL, str(work / 'k.metal'), '-o', str(work / 'k.air')], check=True, capture_output=True)
                    subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(work / 'k.air'), '-o', str(work / 'k.metallib')], check=True, capture_output=True)
                    if imm_b is not None:
                        cases = [(0, const_c)]
                    else:
                        cases = [
                            (high | low, const_c)
                            for high in (0, 32, 0x80000000, 0x7fffffe0, 0xffffffe0, 0xdaa06cc0)
                            for low in range(32)
                        ]
                    words = array.array('I', [v for b, c in cases for v in (b, c, *([0xcdcdcdcd] * 64))])
                    (work / 'io.bin').write_bytes(words.tobytes())
                    r = subprocess.run([str(work / 'run'), str(work / 'k.metallib'), str(work / 'io.bin')], capture_output=True, text=True, timeout=60)
                    self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                    words = array.array('I')
                    words.frombytes((work / 'io.bin').read_bytes())
                    for i, (b, c) in enumerate(cases):
                        offset = imm_b if imm_b is not None else (b % 32)
                        for lane in range(32):
                            lo = lane & ((c >> 8) & 31)
                            hi = lo | ((c & 31) & ~((c >> 8) & 31))
                            src = ((offset & ~((c >> 8) & 31)) | lo, lane - offset, lane + offset, lane ^ offset)[mode]
                            valid = src >= lo if mode == 1 else src <= hi
                            expected = [src if valid else lane, int(valid)]
                            got = list(words[i * 66 + 2 + lane * 2:i * 66 + 4 + lane * 2])
                            self.assertEqual(got, expected, f'lane={lane} b={b:#x} c={c:#x}')


class TestFswzaddFold(unittest.TestCase):
    BASE = '''#include <metal_stdlib>
using namespace metal;

kernel void main0(device float* o [[buffer(0)]], uint gl_SubgroupInvocationID [[thread_index_in_simdgroup]])
{
    float _32 = o[0];
    float _34 = o[1];
    %s
}
'''

    def test_uniform_x_y_and_general_patterns(self):
        # Uniform add (pn=0x00)
        src_add = self.BASE % (
            'uint _64 = (0u >> ((gl_SubgroupInvocationID & 3u) << 1u)) & 3u;\n'
            '    o[2] = (_32 * float4(1.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_add)
        self.assertEqual(n, 1)
        self.assertIn('o[2] = (_32 + _34);', out)
        self.assertNotIn('float4(', out)
        self.assertNotIn('_64', out)

        # Uniform drop-A (pn=0xff) -> pure `_34` (0 multiplies, avoids 0.0 * Inf -> NaN)
        src_da = self.BASE % (
            'uint _64 = (255u >> ((gl_SubgroupInvocationID & 3u) << 1u)) & 3u;\n'
            '    o[2] = (_32 * float4(1.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_da)
        self.assertEqual(n, 1)
        self.assertIn('o[2] = _34;', out)
        self.assertNotIn('select(', out)
        self.assertNotIn('float4(', out)

        # 1-bit X-derivative (pn=0x99: lanes 0,2 -> b-a; lanes 1,3 -> a-b)
        src_x = self.BASE % (
            'uint _64 = (153u >> ((gl_SubgroupInvocationID & 3u) << 1u)) & 3u;\n'
            '    o[2] = (_32 * float4(1.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_x)
        self.assertEqual(n, 1)
        self.assertIn('select((_34 - _32), (_32 - _34), (gl_SubgroupInvocationID & 1u) != 0u)', out)
        self.assertNotIn('float4(', out)

        # 1-bit Y-derivative (pn=0xa5: lanes 0,1 -> b-a; lanes 2,3 -> a-b)
        src_y = self.BASE % (
            'uint _64 = (165u >> ((gl_SubgroupInvocationID & 3u) << 1u)) & 3u;\n'
            '    o[2] = (_32 * float4(1.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_y)
        self.assertEqual(n, 1)
        self.assertIn('select((_34 - _32), (_32 - _34), (gl_SubgroupInvocationID & 2u) != 0u)', out)
        self.assertNotIn('float4(', out)

        # General 4-lane (pn=0xe4: lane 0 a+b, lane 1 b-a, lane 2 a-b, lane 3 b)
        src_g = self.BASE % (
            'uint _64 = (228u >> ((gl_SubgroupInvocationID & 3u) << 1u)) & 3u;\n'
            '    o[2] = (_32 * float4(1.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_g)
        self.assertEqual(n, 1)
        self.assertIn(
            'select(select((_32 + _34), (_34 - _32), (gl_SubgroupInvocationID & 1u) != 0u), '
            'select((_32 - _34), _34, (gl_SubgroupInvocationID & 1u) != 0u), (gl_SubgroupInvocationID & 2u) != 0u)',
            out,
        )
        self.assertNotIn('float4(', out)
        self.assertEqual(dmsh_rewrite.fswzadd_fold(out), (out, 0))

    def test_direct_quad_lane_lut_and_non_unit_lut_rejected(self):
        src_direct = self.BASE % (
            'const float4 _50 = float4(-1.0, -1.0, -1.0, -1.0);\n'
            '    const float4 _51 = float4(-1.0, -1.0, -1.0, -1.0);\n'
            '    uint _52 = gl_SubgroupInvocationID & 3u;\n'
            '    float _53 = _32 * _50[_52];\n'
            '    float _54 = _34 * _51[_52];\n'
            '    o[2] = _53 + _54;'
        )
        out, n = dmsh_rewrite.fswzadd_fold(src_direct)
        self.assertEqual(n, 1)
        self.assertIn('o[2] = (-_32 - _34);', out)
        self.assertNotIn('_50', out)
        self.assertNotIn('_52', out)

        src_bad = self.BASE % (
            'uint _64 = gl_SubgroupInvocationID & 3u;\n'
            '    o[2] = (_32 * float4(2.0, -1.0, 1.0, 0.0)[_64]) + (_34 * float4(1.0, 1.0, -1.0, 1.0)[_64]);'
        )
        self.assertEqual(dmsh_rewrite.fswzadd_fold(src_bad), (src_bad, 0))

    @unittest.skipUnless(HAS_GPU_CHAIN, 'requires macOS Xcode Metal toolchain + dmsh_xlate + spirv-cross')
    def test_gpu_parity_and_inf_nan_fix(self):
        test_dmsh_shfl = importlib.import_module('test_dmsh_shfl')
        with tempfile.TemporaryDirectory(prefix='w62_fswz_') as tmp:
            work = Path(tmp)
            (work / 'run.m').write_text(test_dmsh_shfl.RUNNER, encoding='utf-8')
            subprocess.run(
                ['clang', '-fobjc-arc', '-O1', '-I', str(GFX_TESTS), str(work / 'run.m'),
                 '-framework', 'Metal', '-framework', 'Foundation', '-o', str(work / 'run')],
                check=True, capture_output=True,
            )
            probe = subprocess.run([str(work / 'run'), str(work / 'none.metallib'), str(work / 'none.bin')], capture_output=True, text=True, timeout=60)
            if probe.returncode == 2:
                self.skipTest(probe.stdout.strip())
            lx = (1.0, -1.0, 1.0, 0.0)
            ly = (1.0, 1.0, -1.0, 1.0)
            for pn in (0x00, 0xff, 0x99, 0xa5, 0xe4):
                with self.subTest(pn=hex(pn)):
                    msl = _translate_cs(work, _build_fswzadd_program(pn), arch='sm50')
                    folded, cnt = dmsh_rewrite.fswzadd_fold(msl)
                    self.assertEqual(cnt, 1, msl)
                    self.assertNotIn('float4(1.0, -1.0, 1.0, 0.0)', folded)
                    (work / 'k.metal').write_text(test_dmsh_shfl.harness(folded), encoding='utf-8')
                    subprocess.run([*MAC_METAL, str(work / 'k.metal'), '-o', str(work / 'k.air')], check=True, capture_output=True)
                    subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(work / 'k.air'), '-o', str(work / 'k.metallib')], check=True, capture_output=True)
                    pairs = [(2.5, 7.25), (-3.0, 1.5)]
                    if pn == 0xff:
                        pairs.append((float('inf'), 3.5))
                    words = array.array('I')
                    for a, b in pairs:
                        words.append(struct.unpack('<I', struct.pack('<f', a))[0])
                        words.append(struct.unpack('<I', struct.pack('<f', b))[0])
                        words.extend([0xcdcdcdcd] * 64)
                    (work / 'io.bin').write_bytes(words.tobytes())
                    r = subprocess.run([str(work / 'run'), str(work / 'k.metallib'), str(work / 'io.bin')], capture_output=True, text=True, timeout=60)
                    self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
                    out_w = array.array('I')
                    out_w.frombytes((work / 'io.bin').read_bytes())
                    for ci, (a, b) in enumerate(pairs):
                        for lane in range(32):
                            mode = (pn >> (2 * (lane & 3))) & 3
                            if mode == 3:
                                exp = b
                            else:
                                exp = a * lx[mode] + b * ly[mode]
                            got_u = out_w[ci * 66 + 2 + lane * 2]
                            exp_u = struct.unpack('<I', struct.pack('<f', exp))[0]
                            self.assertEqual(got_u, exp_u, f'pn={pn:#x} a={a} b={b} lane={lane}')


class TestGatherOffsetsDeadStripping(unittest.TestCase):
    def test_strips_dead_wrappers_and_unused_arrays_keeps_live_array(self):
        tgo = importlib.import_module('test_dmsh_gather_offsets')
        src = (
            tgo.HEAD
            + 'constant spvUnsafeArray<int2, 4> _live = spvUnsafeArray<int2, 4>({ int2(0), int2(1, 0), int2(0, 1), int2(1) });\n'
            + 'kernel void k(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device int2* o [[buffer(0)]], float2 c [[thread_position_in_grid]])\n{\n'
            + '    float4 a = spvGatherConstOffsets(t, s, _9, component::x, c);\n'
            + '    o[0] = _live[int(a.x) & 3];\n'
            + '}\n'
        )
        out = dmsh_rewrite.gather_offsets(src)
        self.assertNotIn('spvGatherConstOffsets', out)
        self.assertNotIn('spvGatherReturn', out)
        self.assertNotIn('constant spvUnsafeArray<int2, 4> _9', out)
        self.assertNotIn('constant spvUnsafeArray<int2, 4> _8', out)
        self.assertNotIn('constant spvUnsafeArray<int2, 4> _7', out)
        self.assertIn('constant spvUnsafeArray<int2, 4> _live', out)
        self.assertIn('(t.gather(s, c, int2(0, 0), component::x).wzxy)', out)


class TestDmshFetchWidened(unittest.TestCase):
    SEP_FS = '''#include <metal_stdlib>
using namespace metal;

struct _16 { float4 _m0[16]; };
struct spvDescriptorSetBuffer0
{
    texture2d<float> fp_t_sep_0 [[id(0)]];
    sampler fp_s_sep_1 [[id(1)]];
    constant _16* fp_c3 [[id(2)]];
};

struct main0_out
{
    float4 m_46 [[color(0)]];
    float4 m_47 [[color(1)]];
    float4 m_48 [[color(2)]];
    float4 m_49 [[color(3)]];
    float4 m_50 [[color(4)]];
    float4 m_51 [[color(5)]];
    float4 m_52 [[color(6)]];
    float4 m_53 [[color(7)]];
    float gl_FragDepth [[depth(any)]];
};

fragment main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    float2 _123 = gl_FragCoord.xy * (*spvDescriptorSet0.fp_c3)._m0[6].xy;
    float4 _84 = spvDescriptorSet0.fp_t_sep_0.sample(spvDescriptorSet0.fp_s_sep_1, select(_123, float2(0.0), isnan(_123)), level(0.0f)).xyzw;
    out.m_46 = _84;
    out.m_47 = _84;
    out.m_48 = _84;
    out.m_49 = _84;
    out.m_50 = _84;
    out.m_51 = _84;
    out.m_52 = _84;
    out.m_53 = _84;
    out.gl_FragDepth = 0.5;
    return out;
}
'''
    SEP_BINDINGS = [
        {'kind': abi.KIND_TEX, 'msl_name': 'fp_t_sep_0', 'reg': 128},
        {'kind': abi.KIND_SAMP, 'msl_name': 'fp_s_sep_1', 'reg': 1},
    ]

    READ_FS = '''#include <metal_stdlib>
using namespace metal;

struct spvDescriptorSetBuffer0
{
    texture2d<float> fp_t_sep_0 [[id(0)]];
};

struct main0_out
{
    float4 m_46 [[color(0)]];
    float gl_FragDepth [[depth(greater)]];
};

fragment main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    int2 _45 = int2(gl_FragCoord.xy);
    float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(_45), 0);
    out.m_46 = _84;
    out.gl_FragDepth = 0.25;
    return out;
}
'''

    def test_lod0_separate_sampler_vec_alias_8mrt_and_depth_preserved(self):
        for lod in ('level(0.0)', 'level(0.0f)', 'level(float(0))', 'level(0)', 'bias(0.0)', 'gradient2d(float2(0.0), float2(0.0))'):
            with self.subTest(lod=lod):
                src = self.SEP_FS.replace('level(0.0f)', lod)
                v, meta = dmsh_fetch.fold(src, self.SEP_BINDINGS)
                self.assertIsNotNone(v, meta)
                self.assertEqual(meta['calls'], [{'fc': 0, 'tex_reg': 128, 'frag_pos': [[0, 6, 0], [0, 6, 1]]}])
                self.assertEqual(meta['mixed_regs'], [])
                self.assertEqual([o['color'] for o in meta['outputs']], list(range(8)))
                self.assertIn('float gl_FragDepth [[depth(any)]];', v.split('struct main0_out_f', 1)[1])
                self.assertIn('out.gl_FragDepth = r.gl_FragDepth;', v)
        # Non-zero LOD must NOT be rewritten
        v_bad, why = dmsh_fetch.fold(self.SEP_FS.replace('level(0.0f)', 'level(1.0)'), self.SEP_BINDINGS)
        self.assertIsNone(v_bad)
        self.assertEqual(why, 'no rewritable sample')

    def test_frag_pix_integer_read_and_offset_rejected(self):
        for expr in (
            'int2 _45 = int2(gl_FragCoord.xy);\n    float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(_45), 0);',
            'float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(gl_FragCoord.xy));',
            'float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(gl_FragCoord.xy), 0);',
            'float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(int2(gl_FragCoord.xy)));',
        ):
            with self.subTest(expr=expr):
                src = self.READ_FS.replace(
                    'int2 _45 = int2(gl_FragCoord.xy);\n    float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(_45), 0);',
                    expr,
                )
                v, meta = dmsh_fetch.fold(src, self.SEP_BINDINGS)
                self.assertIsNotNone(v, meta)
                self.assertEqual(meta['calls'], [{'fc': 0, 'tex_reg': 128, 'tiled': 1, 'coord': 'frag_pix'}])
                self.assertEqual(meta['mixed_regs'], [])
                self.assertIn('float gl_FragDepth [[depth(greater)]];', v.split('struct main0_out_f', 1)[1])
        # Non-zero mip or offset pixel read must be rejected
        for bad_expr in (
            'float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(gl_FragCoord.xy), 1);',
            'float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(gl_FragCoord.xy) + uint2(1u, 0u), 0);',
        ):
            src = self.READ_FS.replace(
                'int2 _45 = int2(gl_FragCoord.xy);\n    float4 _84 = spvDescriptorSet0.fp_t_sep_0.read(uint2(_45), 0);',
                bad_expr,
            )
            self.assertEqual(dmsh_fetch.fold(src, self.SEP_BINDINGS), (None, 'no rewritable sample'))

    @unittest.skipUnless(HAS_MAC_METAL, 'requires macOS Xcode Metal compiler')
    def test_widened_shaders_compile_macosx_and_iphoneos(self):
        tdf = importlib.import_module('test_dmsh_fetch')
        with tempfile.TemporaryDirectory(prefix='w62_fetch_') as td:
            root = Path(td)
            for name, src in (('sep8_depth', self.SEP_FS), ('read_pix_depth', self.READ_FS)):
                v, meta = dmsh_fetch.fold(src, self.SEP_BINDINGS)
                self.assertIsNotNone(v, meta)
                for sdk in ('macosx', 'iphoneos'):
                    with self.subTest(name=name, sdk=sdk):
                        tdf.compile_lib(v, root, f'{name}_{sdk}', sdk)


class TestPsoOfflinePoolAndMeshClustering(unittest.TestCase):
    def test_mesh_batch_clustering_by_mesh_lib_leaves_computes_unclustered(self):
        def mk_mesh(mlib, idx):
            return pso_offline.MeshPipe(
                obj=(f'o{idx}_b', 'main0'),
                mesh=(mlib, 'main0'),
                frag=(f'p{idx}_b', 'main0'),
                obj_threads=32, mesh_threads=32, payload=16,
                samples=1, a2c=False,
                colours=(pso_offline.DEFAULT_COLOUR,) * 8,
            )
        meshes = [mk_mesh('m2_b', 0), mk_mesh('m1_b', 1), mk_mesh('m2_b', 2), mk_mesh('m1_b', 3)]
        computes = [('c2_b', 'main0'), ('c1_b', 'main0'), ('c2_b', 'main1'), ('c1_b', 'main1')]
        groups = pso_offline.groups_of([], [*computes, *meshes], 5, compute_size=2, mesh_size=2)
        by_name = {n: c for n, _, c in groups}
        self.assertEqual(by_name['c00001'], computes[:2])
        self.assertEqual(by_name['c00002'], computes[2:])
        self.assertEqual(by_name['m00001'], [meshes[0], meshes[2]])
        self.assertEqual(by_name['m00002'], [meshes[1], meshes[3]])
        # Single mesh batch preserves original interleaved order
        groups_single = pso_offline.groups_of([], meshes, 5, mesh_size=4)
        self.assertEqual(groups_single, [('m00001', [], meshes)])

    @unittest.skipUnless(HAS_MAC_METAL, 'requires macOS Xcode Metal compiler')
    def test_cut_cache_pools_pruned_and_needs_cut_slices_across_batches(self):
        src = (
            '#include <metal_stdlib>\nusing namespace metal;\n'
            'constant bool dm_border_off [[function_constant(210)]];\n'
            'vertex float4 main0() { return float4(dm_border_off ? 1.0 : 0.0); }\n'
            'vertex float4 main0_z() { return float4(dm_border_off ? 0.5 : 0.0); }\n'
            'fragment float4 f0() { return float4(1.0); }\n'
            'fragment float4 f1() { return float4(0.5); }\n'
        )
        with tempfile.TemporaryDirectory(prefix='w62_cut_') as td:
            root = Path(td)
            msl = root / 'multi.metal'
            msl.write_text(src, encoding='utf-8')
            air = root / 'multi.air'
            lib = root / 'v_bp.metallib'
            subprocess.run([*MAC_METAL, str(msl), '-o', str(air)], check=True, capture_output=True)
            subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air), '-o', str(lib)], check=True, capture_output=True)
            pso_offline._cut_cache.clear()
            pso_offline._cut_cache_stat.clear()
            calls = []
            orig_cut = dmsh_side.cut
            def spy_cut(*a, **kw):
                calls.append(a[1:])
                return orig_cut(*a, **kw)
            bases = [('v_bp', 'main0_z', 'v_bp', 'f0')]
            with mock.patch.object(dmsh_side, 'cut', side_effect=spy_cut):
                r1 = pso_offline.real_libraries(str(root), bases, root / 'w1')
                self.assertTrue((Path(r1) / 'v_bp@main0_z.metallib').is_file())
                self.assertTrue((Path(r1) / 'v_bp.metallib').is_file())
                first_cuts = len(calls)
                self.assertEqual(first_cuts, 2)
                # Second batch / second GPU architecture hits _cut_cache with 0 new dmsh_side.cut calls
                r2 = pso_offline.real_libraries(str(root), bases, root / 'w2')
                self.assertEqual(len(calls), first_cuts)
                self.assertEqual(
                    (Path(r1) / 'v_bp@main0_z.metallib').read_bytes(),
                    (Path(r2) / 'v_bp@main0_z.metallib').read_bytes(),
                )
                self.assertGreaterEqual(len(pso_offline._cut_cache), 2)


class TestChainConsistency(unittest.TestCase):
    def test_dmsh_chain_header_matches_script(self):
        expected = dmsh_chain.version()
        header = (REPO / 'dm' / 'gfx' / 'nvn' / 'dmsh_chain.h').read_text(encoding='utf-8')
        self.assertIn(f'#define DMSH_CHAIN "{expected}"', header)


if __name__ == '__main__':
    unittest.main()
