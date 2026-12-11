"""Wave 27 Track W27-B: dmsh_pcomp.py Fleet Pass-as-Compute Phase 2 tests.

Covers:
1. Exact per-pixel perspective-interpolated [[clip_distance]] support (SPIRV-Cross
   `float gl_ClipDistance [[clip_distance]] [8];`, alternate `[8] [[clip_distance]]`,
   scalar `float gl_ClipDistance [[clip_distance]];`, and real `[[user(clipN)]]` companions).
2. Constant-zero [[viewport_array_index]] / [[render_target_array_index]] support
   (explicit 0/0u/uint(0) or zero-initialized) and strict refusal of dynamic or non-zero writes.
3. calculate_clamped_lod / calculate_unclamped_lod quad-gradient lowering for texture2d,
   texture2d_array, depth2d, depth2d_array, and texture3d, preserving default gradient_samples()
   refusal and SIMD-group negative controls.
4. macOS Metal 4 compilation and Apple Silicon GPU render-vs-compute equivalence test
   gated on sys.platform == 'darwin'.
"""
import ast
import math
from pathlib import Path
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


VS_CLIP_ARRAY = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    float gl_ClipDistance [[clip_distance]] [8];
    float gl_ClipDistance_0 [[user(clip0)]];
    float gl_ClipDistance_1 [[user(clip1)]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ClipDistance[0] = q.x - 0.5;
    out.gl_ClipDistance[1] = 0.85 - q.y;
    out.gl_ClipDistance_0 = out.gl_ClipDistance[0];
    out.gl_ClipDistance_1 = out.gl_ClipDistance[1];
    return out;
}
'''

VS_CLIP_ARRAY_ALT = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    float gl_ClipDistance [4] [[clip_distance]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ClipDistance[0] = q.x - 0.5;
    return out;
}
'''

VS_CLIP_SCALAR = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    float gl_ClipDistance [[clip_distance]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ClipDistance = q.x - 0.5;
    return out;
}
'''

VS_CONST_ZERO_VP_LAYER = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    uint gl_ViewportIndex [[viewport_array_index]];
    uint gl_Layer [[render_target_array_index]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ViewportIndex = 0u;
    out.gl_Layer = 0;
    return out;
}
'''

FS_SIMPLE = '''#include <metal_stdlib>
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
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float4 c = spvDescriptorSet0.t0.sample(spvDescriptorSet0.s0, in.m_uv);
    out.m_0 = float4(in.m_uv, c.x, 1.0);
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''

FS_CALC_LOD_ALL = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct spvDescriptorSetBuffer0
{
    texture2d<float> t2 [[id(0)]];
    texture2d_array<float> t2a [[id(1)]];
    depth2d<float> d2 [[id(2)]];
    depth2d_array<float> d2a [[id(3)]];
    texture3d<float> t3 [[id(4)]];
    sampler s0 [[id(5)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

struct main0_in
{
    float2 m_uv [[user(locn0)]];
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float2 uv = in.m_uv;
    float3 uvw = float3(uv, 0.5);
    float a = spvDescriptorSet0.t2.calculate_clamped_lod(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.t2.calculate_unclamped_lod(spvDescriptorSet0.s0, uv);
    float b = spvDescriptorSet0.t2a.calculate_clamped_lod(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.t2a.calculate_unclamped_lod(spvDescriptorSet0.s0, uv);
    float c = spvDescriptorSet0.d2.calculate_clamped_lod(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.d2.calculate_unclamped_lod(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.d2a.calculate_clamped_lod(spvDescriptorSet0.s0, uv)
            + spvDescriptorSet0.d2a.calculate_unclamped_lod(spvDescriptorSet0.s0, uv);
    float d = spvDescriptorSet0.t3.calculate_clamped_lod(spvDescriptorSet0.s0, uvw)
            + spvDescriptorSet0.t3.calculate_unclamped_lod(spvDescriptorSet0.s0, uvw);
    out.m_0 = float4(a, b, c, d);
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''


def mac_metal():
    for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body:
        if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MAC_METAL' for t in n.targets):
            import dmsh_chain
            return eval(compile(ast.Expression(n.value), 'dmsh_build.py', 'eval'), {'dmsh_chain': dmsh_chain})
    raise AssertionError('no MAC_METAL in dmsh_build.py')


class W27PcompFleet(unittest.TestCase):
    def test_clip_distance_array_spirvcross_syntax(self):
        msl, info = dmsh_pcomp.compose(VS_CLIP_ARRAY, FS_SIMPLE)
        self.assertTrue(info.get('clip_distance'))
        self.assertEqual(info['colors'], 1)
        self.assertNotIn('[[clip_distance]]', msl)
        self.assertIn('    float gl_ClipDistance [8];', msl)
        self.assertIn(
            'for (uint dm_ci = 0u; dm_ci < 8u; dm_ci++) '
            'dm_cov = dm_cov && ((dm_bp.x * dm_o0.gl_ClipDistance[dm_ci] + dm_bp.y * dm_o1.gl_ClipDistance[dm_ci] + dm_bp.z * dm_o2.gl_ClipDistance[dm_ci]) >= 0.0f);',
            msl,
        )
        # Clip check must happen after dm_bp and before dm_body_main0 (helper lanes stay alive).
        self.assertLess(msl.index('float3 dm_bp = dm_bw / dm_sw;'), msl.index('dm_o0.gl_ClipDistance[dm_ci]'))
        self.assertLess(msl.index('dm_o0.gl_ClipDistance[dm_ci]'), msl.index('dm_f::dm_body_main0('))

    def test_clip_distance_array_alt_and_scalar(self):
        msl_alt, info_alt = dmsh_pcomp.compose(VS_CLIP_ARRAY_ALT, FS_SIMPLE)
        self.assertTrue(info_alt.get('clip_distance'))
        self.assertNotIn('[[clip_distance]]', msl_alt)
        self.assertIn('    float gl_ClipDistance [4];', msl_alt)
        self.assertIn('dm_ci < 4u', msl_alt)

        msl_sc, info_sc = dmsh_pcomp.compose(VS_CLIP_SCALAR, FS_SIMPLE)
        self.assertTrue(info_sc.get('clip_distance'))
        self.assertNotIn('[[clip_distance]]', msl_sc)
        self.assertIn('    float gl_ClipDistance;', msl_sc)
        self.assertIn(
            'dm_cov = dm_cov && ((dm_bp.x * dm_o0.gl_ClipDistance + dm_bp.y * dm_o1.gl_ClipDistance + dm_bp.z * dm_o2.gl_ClipDistance) >= 0.0f);',
            msl_sc,
        )

    def test_clip_distance_non_float_refused(self):
        bad_vs = VS_CLIP_SCALAR.replace('float gl_ClipDistance [[clip_distance]];', 'int gl_ClipDistance [[clip_distance]];')
        with self.assertRaises(ValueError) as ctx:
            dmsh_pcomp.compose(bad_vs, FS_SIMPLE)
        self.assertIn('clip distances', str(ctx.exception))

    def test_const_zero_viewport_and_layer_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_CONST_ZERO_VP_LAYER, FS_SIMPLE)
        self.assertTrue(info.get('const_zero_layer'))
        self.assertNotIn('[[viewport_array_index]]', msl)
        self.assertNotIn('[[render_target_array_index]]', msl)
        self.assertIn('    uint gl_ViewportIndex;', msl)
        self.assertIn('    uint gl_Layer;', msl)

        # Also admit zero-initialized (no explicit assignment) and uint(0) / uint(0u).
        vs_implicit = (
            VS_CONST_ZERO_VP_LAYER
            .replace('    out.gl_ViewportIndex = 0u;\n', '')
            .replace('    out.gl_Layer = 0;\n', '    out.gl_Layer = uint(0u);\n')
        )
        msl2, info2 = dmsh_pcomp.compose(vs_implicit, FS_SIMPLE)
        self.assertTrue(info2.get('const_zero_layer'))
        self.assertNotIn('[[viewport_array_index]]', msl2)
        self.assertNotIn('[[render_target_array_index]]', msl2)

    def test_dynamic_or_nonzero_viewport_and_layer_refused(self):
        bad_writes = [
            'out.gl_ViewportIndex = 1u;',
            'out.gl_ViewportIndex = uint(gl_VertexIndex);',
            'out.gl_ViewportIndex += 1u;',
            'out.gl_ViewportIndex++;',
            'out.gl_Layer = 2u;',
            'out.gl_Layer = uint(int(gl_VertexIndex));',
        ]
        for stmt in bad_writes:
            if 'gl_ViewportIndex' in stmt:
                bad_vs = VS_CONST_ZERO_VP_LAYER.replace('out.gl_ViewportIndex = 0u;', stmt)
            else:
                bad_vs = VS_CONST_ZERO_VP_LAYER.replace('out.gl_Layer = 0;', stmt)
            with self.assertRaises(ValueError, msg=stmt) as ctx:
                dmsh_pcomp.compose(bad_vs, FS_SIMPLE)
            self.assertIn('clip distances or a layer', str(ctx.exception))

    def test_calculate_lod_lowering_and_negative_controls(self):
        msl, info = dmsh_pcomp.compose(VS_CLIP_ARRAY, FS_CALC_LOD_ALL)
        self.assertTrue(info.get('clip_distance'))
        self.assertTrue(info.get('calc_lod'))
        for sig in (
            'float dm_calc_unclamped_lod(texture2d<T> t, sampler s, float2 c)',
            'float dm_calc_clamped_lod(texture2d<T> t, sampler s, float2 c)',
            'float dm_calc_unclamped_lod(texture2d_array<T> t, sampler s, float2 c)',
            'float dm_calc_clamped_lod(texture2d_array<T> t, sampler s, float2 c)',
            'float dm_calc_unclamped_lod(depth2d<float> t, sampler s, float2 c)',
            'float dm_calc_clamped_lod(depth2d<float> t, sampler s, float2 c)',
            'float dm_calc_unclamped_lod(depth2d_array<float> t, sampler s, float2 c)',
            'float dm_calc_clamped_lod(depth2d_array<float> t, sampler s, float2 c)',
            'float dm_calc_unclamped_lod(texture3d<T> t, sampler s, float3 c)',
            'float dm_calc_clamped_lod(texture3d<T> t, sampler s, float3 c)',
        ):
            self.assertIn(sig, msl)

        ns_f = msl[msl.index('namespace dm_f {'):msl.index('struct dm_pc_blend')]
        self.assertNotIn('calculate_clamped_lod', ns_f)
        self.assertNotIn('calculate_unclamped_lod', ns_f)
        self.assertIn('dm_calc_clamped_lod(spvDescriptorSet0.t2, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_calc_unclamped_lod(spvDescriptorSet0.t2, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_calc_clamped_lod(spvDescriptorSet0.t2a, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_calc_clamped_lod(spvDescriptorSet0.d2, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_calc_clamped_lod(spvDescriptorSet0.d2a, spvDescriptorSet0.s0, uv)', ns_f)
        self.assertIn('dm_calc_unclamped_lod(spvDescriptorSet0.t3, spvDescriptorSet0.s0, uvw)', ns_f)

        # Direct gradient_samples() keeps refusing calculate_*_lod unless allow_calc_lod=True.
        with self.assertRaises(ValueError):
            dmsh_pcomp.gradient_samples('x = t.calculate_clamped_lod(s, uv);')
        with self.assertRaises(ValueError):
            dmsh_pcomp.gradient_samples('x = t.calculate_unclamped_lod(s, uv);')
        self.assertEqual(
            dmsh_pcomp.gradient_samples('x = t.calculate_clamped_lod(s, uv);', allow_calc_lod=True),
            'x = dm_calc_clamped_lod(t, s, uv);',
        )

        # SIMD-group and quad intrinsics MUST still be refused!
        for bad_call in ('simd_sum(uv.x)', 'simd_shuffle(uv.x, 0u)', 'simd_ballot(true)', 'quad_shuffle(uv.x, 0u)'):
            bad_fs = FS_SIMPLE.replace('float4 c =', f'float z = float({bad_call}); float4 c = float4(z) +')
            with self.assertRaises(ValueError, msg=bad_call):
                dmsh_pcomp.compose(VS_CLIP_ARRAY, bad_fs)

    def test_lod_math_model(self):
        # Verify isotropic quad-gradient LOD formula for 64x64 texture with 7 mips (0..6):
        # scale=2.0 -> 2 texels per pixel -> unclamped=1.0, clamped=1.0
        # scale=0.25 -> 0.25 texels per pixel -> unclamped=-2.0, clamped=0.0
        # scale=128.0 -> 128 texels per pixel -> unclamped=7.0, clamped=6.0
        W, H, mips = 64.0, 64.0, 7
        for scale, exp_unclamped, exp_clamped in ((2.0, 1.0, 1.0), (0.25, -2.0, 0.0), (128.0, 7.0, 6.0)):
            gx = (scale / W * W, 0.0)
            gy = (0.0, scale / H * H)
            dot_x = gx[0] * gx[0] + gx[1] * gx[1]
            dot_y = gy[0] * gy[0] + gy[1] * gy[1]
            unclamped = 0.5 * math.log2(max(max(dot_x, dot_y), 1e-20))
            clamped = max(0.0, min(unclamped, float(max(mips, 1) - 1)))
            self.assertAlmostEqual(unclamped, exp_unclamped, places=5)
            self.assertAlmostEqual(clamped, exp_clamped, places=5)

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'macOS Metal 4 GPU check')
    def test_macos_metal4_compile_and_gpu_equivalence(self):
        import ios_metal

        # 1. Compile all new Phase 2 shapes with both macOS Metal 4 and iOS Metal compilers.
        cases = [
            ('clip_arr', VS_CLIP_ARRAY, FS_SIMPLE),
            ('clip_alt', VS_CLIP_ARRAY_ALT, FS_SIMPLE),
            ('clip_scalar', VS_CLIP_SCALAR, FS_SIMPLE),
            ('const_zero_vp', VS_CONST_ZERO_VP_LAYER, FS_SIMPLE),
            ('calc_lod_all', VS_CLIP_ARRAY, FS_CALC_LOD_ALL),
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
            # Exercises:
            # - [[clip_distance]] [8] half-screen + upper-band clip planes (clipped pixels stay at sentinel clear color!)
            # - constant-0 [[viewport_array_index]]
            # - calculate_clamped_lod & calculate_unclamped_lod on mipmapped texture2d (both >0 and <0 unclamped LOD!)
            vs_eq = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
    float gl_ClipDistance [[clip_distance]] [8];
    uint gl_ViewportIndex [[viewport_array_index]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ClipDistance[0] = q.x - 0.5;
    out.gl_ClipDistance[1] = 0.85 - q.y;
    out.gl_ViewportIndex = 0u;
    return out;
}
'''
            fs_eq = '''#include <metal_stdlib>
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
};

static __attribute__((always_inline)) main0_out dm_body_main0(main0_in in, constant spvDescriptorSetBuffer0& spvDescriptorSet0)
{
    main0_out out = {};
    float2 uv2 = in.m_uv * 2.0;
    float2 uvq = in.m_uv * 0.25;
    float c_hi = spvDescriptorSet0.t0.calculate_clamped_lod(spvDescriptorSet0.s0, uv2);
    float u_hi = spvDescriptorSet0.t0.calculate_unclamped_lod(spvDescriptorSet0.s0, uv2);
    float c_lo = spvDescriptorSet0.t0.calculate_clamped_lod(spvDescriptorSet0.s0, uvq);
    float u_lo = spvDescriptorSet0.t0.calculate_unclamped_lod(spvDescriptorSet0.s0, uvq);
    out.m_0 = float4(c_hi, u_hi, c_lo, u_lo);
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''
            pc_msl, info = dmsh_pcomp.compose(vs_eq, fs_eq)
            self.assertTrue(info.get('clip_distance'))
            self.assertTrue(info.get('const_zero_layer'))
            self.assertTrue(info.get('calc_lod'))
            libs = {}
            for tag, src in (('vs', vs_eq), ('fs', fs_eq), ('pc', pc_msl)):
                mp = Path(td) / f'eq_{tag}.metal'
                air = Path(td) / f'eq_{tag}.air'
                lib = Path(td) / f'eq_{tag}.metallib'
                mp.write_text(src)
                subprocess.run(mac_metal() + [str(mp), '-o', str(air)], check=True)
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air), '-o', str(lib)], check=True)
                libs[tag] = str(lib)

            runner_m = Path(td) / 'gpu_eq_w27.m'
            runner_bin = Path(td) / 'gpu_eq_w27'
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
struct fs_args { uint64_t t0; uint64_t s0; };

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("NO_GPU\n"); return 0; }
        NSError *err = nil;
        id<MTLLibrary> libV = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
        id<MTLLibrary> libF = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]] error:&err];
        id<MTLLibrary> libP = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[3]]] error:&err];
        uint32_t W = 64, H = 64;

        MTLTextureDescriptor *td0 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:YES];
        td0.storageMode = MTLStorageModeShared; td0.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex0 = [dev newTextureWithDescriptor:td0];

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.mipFilter = MTLSamplerMipFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

        struct fs_args fargs = { tex0.gpuResourceID._impl, smp.gpuResourceID._impl };
        id<MTLBuffer> bArgs = [dev newBufferWithBytes:&fargs length:sizeof(fargs) options:MTLResourceStorageModeShared];

        MTLTextureDescriptor *tdC = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        tdC.storageMode = MTLStorageModeShared; tdC.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        id<MTLTexture> texRef = [dev newTextureWithDescriptor:tdC];
        id<MTLTexture> texPC  = [dev newTextureWithDescriptor:tdC];

        // Pre-fill texPC with the exact same sentinel clear color as the render pass!
        float *initPx = (float *)malloc(W * H * 16);
        for (uint32_t i = 0; i < W * H; i++) {
            initPx[i*4+0] = 0.125f; initPx[i*4+1] = 0.25f; initPx[i*4+2] = 0.375f; initPx[i*4+3] = 0.5f;
        }
        [texPC replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:initPx bytesPerRow:W * 16];

        MTLTextureDescriptor *tdD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
        tdD.storageMode = MTLStorageModeShared; tdD.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> texD = [dev newTextureWithDescriptor:tdD];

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
        rp.colorAttachments[0].texture = texRef;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.125, 0.25, 0.375, 0.5);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:rpso];
        [re setFragmentBuffer:bArgs offset:0 atIndex:0];
        [re useResource:tex0 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];

        id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:cpso];
        [ce setBuffer:bArgs offset:0 atIndex:13];
        [ce setBuffer:bDraw offset:0 atIndex:12];
        [ce setTexture:texPC atIndex:0];
        [ce setTexture:texPC atIndex:8];
        [ce setTexture:texD atIndex:16];
        [ce useResource:tex0 usage:MTLResourceUsageRead];
        [ce dispatchThreadgroups:MTLSizeMake(W / 8, H / 8, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [ce endEncoding];

        [cb commit]; [cb waitUntilCompleted];
        float *refPx = (float *)malloc(W * H * 16), *pcPx = (float *)malloc(W * H * 16);
        [texRef getBytes:refPx bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [texPC  getBytes:pcPx  bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        float maxErr = 0.f; uint32_t bad = 0, clipped = 0, kept = 0;
        for (uint32_t i = 0; i < W * H; i++) {
            int isClip = fabsf(refPx[i*4+0] - 0.125f) < 1e-4f && fabsf(refPx[i*4+3] - 0.5f) < 1e-4f;
            if (isClip) clipped++; else kept++;
            for (uint32_t c = 0; c < 4; c++) {
                float d = fabsf(refPx[i*4+c] - pcPx[i*4+c]);
                if (d > maxErr) maxErr = d;
                if (d > 1e-3f || isnan(d)) bad++;
            }
        }
        printf("OK maxErr=%.7g bad=%u clipped=%u kept=%u\n", maxErr, bad, clipped, kept);
    }
    return 0;
}
''')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal', str(runner_m), '-o', str(runner_bin)], check=True)
            out = subprocess.run([str(runner_bin), libs['vs'], libs['fs'], libs['pc']], capture_output=True, text=True, check=True).stdout.strip()
            if out != 'NO_GPU':
                self.assertIn('bad=0', out, f'GPU render vs dm_pc mismatch: {out}')
                self.assertNotIn('clipped=0', out, f'Expected clipped pixels: {out}')
                self.assertNotIn('kept=0', out, f'Expected kept pixels: {out}')


if __name__ == '__main__':
    unittest.main()
