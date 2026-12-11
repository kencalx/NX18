"""Wave 29 Track W29-C: dmsh_pcomp.py Pass-as-Compute Phase 4 tests.

Covers:
1. Per-function single-assignment SSA zero-prover `_prove_zero_locals` in `_is_const_zero_member`:
   - Smash Bros. Ultimate pattern: `float _126 = as_type<float>(int(gl_InstanceIndex));`
     `float _128 = as_type<float>(int(gl_BaseInstance));`
     `int _131 = as_type<int>(_126) - as_type<int>(_128);`
     `out.gl_ViewportIndex = uint(_131);`
   - Direct `gl_InstanceIndex - gl_BaseInstance`, reverse subtraction `gl_BaseInstance - gl_InstanceIndex`,
     integer `X & 0` / `0u & X`, and `gl_Layer` (`[[render_target_array_index]]`) with `gl_InstanceID == 0`.
2. Strict negative controls (all refused with 'writes clip distances or a layer'):
   - `in.m_16.z` varying/attribute load
   - `gl_VertexIndex - gl_BaseInstance`
   - `gl_InstanceIndex + gl_BaseInstance`
   - Numeric `int(_126) - int(_128)` (float-to-int conversion without `as_type`) and `float(gl_InstanceIndex)`
   - Reassigned local (`_131 = 1;`), incremented local (`_131++`), address-taken local (`&_131`)
   - UBO load, non-zero literal, mutated `gl_InstanceIndex`
3. macOS Metal 4 compilation and Apple Silicon GPU render-vs-compute equivalence test
   (gated on sys.platform == 'darwin') executing VS + FS + `dm_pc` with `baseInstance = 7`.
"""
import ast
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


VS_SMASH_VP = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 m_inst [[user(locn1)]];
    uint gl_ViewportIndex [[viewport_array_index]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]], uint gl_InstanceIndex [[instance_id]], uint gl_BaseInstance [[base_instance]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    float _126 = as_type<float>(int(gl_InstanceIndex));
    float _128 = as_type<float>(int(gl_BaseInstance));
    int _131 = as_type<int>(_126) - as_type<int>(_128);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.m_inst = float4(float(gl_InstanceIndex) / 16.0, float(gl_BaseInstance) / 16.0, float(_131), 1.0);
    out.gl_ViewportIndex = uint(_131);
    return out;
}
'''

VS_DIRECT_SUB = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint gl_ViewportIndex [[viewport_array_index]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]], uint gl_InstanceIndex [[instance_id]], uint gl_BaseInstance [[base_instance]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ViewportIndex = gl_InstanceIndex - gl_BaseInstance;
    return out;
}
'''

VS_LAYER_ZERO = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint gl_Layer [[render_target_array_index]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]], uint gl_InstanceIndex [[instance_id]], uint gl_BaseInstance [[base_instance]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    uint _20 = gl_BaseInstance;
    uint _21 = gl_InstanceIndex;
    int _22 = int(_20) - int(_21);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_Layer = uint(_22);
    return out;
}
'''

VS_BITAND_ZERO = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint gl_ViewportIndex [[viewport_array_index]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    uint _9 = gl_VertexIndex & 0u;
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ViewportIndex = _9;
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
    float4 m_inst [[user(locn1)]];
};

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float4 c = spvDescriptorSet0.t0.sample(spvDescriptorSet0.s0, in.m_uv);
    out.m_0 = float4(c.x * 0.5 + in.m_inst.x, c.y * 0.5 + in.m_inst.y, in.m_inst.z + in.m_uv.x * 0.25, 1.0);
    return out;
}
'''

FS_UV_ONLY = '''#include <metal_stdlib>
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

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float4 c = spvDescriptorSet0.t0.sample(spvDescriptorSet0.s0, in.m_uv);
    out.m_0 = float4(c.xy, in.m_uv.x, 1.0);
    return out;
}
'''


def mac_metal():
    for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body:
        if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MAC_METAL' for t in n.targets):
            import dmsh_chain
            return eval(compile(ast.Expression(n.value), 'dmsh_build.py', 'eval'), {'dmsh_chain': dmsh_chain})
    raise AssertionError('no MAC_METAL in dmsh_build.py')


class W29PcompPhase4(unittest.TestCase):
    def test_smash_ultimate_as_type_bitcast_sub_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_SMASH_VP, FS_SIMPLE)
        self.assertEqual(info['colors'], 1)
        self.assertEqual(info['entry'], 'dm_pc')
        self.assertTrue(info.get('const_zero_layer'))
        self.assertNotIn('viewport_array_index', msl)
        self.assertIn('dm_iid = dm_bi', msl)
        self.assertIn('dm_v::dm_vs(dm_vid, dm_iid, dm_bi)', msl)

    def test_direct_instance_sub_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_DIRECT_SUB, FS_UV_ONLY)
        self.assertTrue(info.get('const_zero_layer'))
        self.assertNotIn('viewport_array_index', msl)

    def test_gl_layer_with_instance_id_zero_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_LAYER_ZERO, FS_UV_ONLY)
        self.assertTrue(info.get('const_zero_layer'))
        self.assertNotIn('render_target_array_index', msl)

    def test_bitand_zero_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_BITAND_ZERO, FS_UV_ONLY)
        self.assertTrue(info.get('const_zero_layer'))
        self.assertNotIn('viewport_array_index', msl)

    def test_negative_controls_strictly_refused(self):
        vs_attr_layer = '''#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;
struct main0_in
{
    float4 m_16 [[attribute(0)]];
};
struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint gl_Layer [[render_target_array_index]];
    float4 gl_Position [[position, invariant]];
};
vertex main0_out main0(main0_in in [[stage_in]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    float _48 = in.m_16.z;
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_Layer = uint(int(_48));
    return out;
}
'''
        vs_ubo_vp = '''#include <metal_stdlib>
#include <simd/simd.h>
using namespace metal;
struct vp_c0_t
{
    float4 _m0[4];
};
struct spvDescriptorSetBuffer0
{
    constant vp_c0_t* vp_c0 [[id(0)]];
};
struct main0_out
{
    float2 m_uv [[user(locn0)]];
    uint gl_ViewportIndex [[viewport_array_index]];
    float4 gl_Position [[position, invariant]];
};
vertex main0_out main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    int _131 = as_type<int>((*spvDescriptorSet0.vp_c0)._m0[0].x);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    out.gl_ViewportIndex = uint(_131);
    return out;
}
'''
        cases = [
            ('attr_in_m16_z', vs_attr_layer),
            ('ubo_load', vs_ubo_vp),
            (
                'vertex_index_minus_base_instance',
                VS_DIRECT_SUB.replace('gl_InstanceIndex - gl_BaseInstance', 'gl_VertexIndex - gl_BaseInstance'),
            ),
            (
                'instance_index_plus_base_instance',
                VS_DIRECT_SUB.replace('gl_InstanceIndex - gl_BaseInstance', 'gl_InstanceIndex + gl_BaseInstance'),
            ),
            (
                'numeric_float_to_int_cast_without_as_type',
                VS_SMASH_VP.replace('as_type<int>(_126) - as_type<int>(_128)', 'int(_126) - int(_128)'),
            ),
            (
                'numeric_int_to_float_cast_without_as_type',
                VS_SMASH_VP.replace('as_type<float>(int(gl_InstanceIndex))', 'float(int(gl_InstanceIndex))'),
            ),
            (
                'reassigned_local',
                VS_SMASH_VP.replace(
                    'out.gl_ViewportIndex = uint(_131);',
                    '_131 = 1;\n    out.gl_ViewportIndex = uint(_131);',
                ),
            ),
            (
                'incremented_local',
                VS_SMASH_VP.replace(
                    'out.gl_ViewportIndex = uint(_131);',
                    '_131++;\n    out.gl_ViewportIndex = uint(_131);',
                ),
            ),
            (
                'address_taken_local',
                VS_SMASH_VP.replace(
                    'out.gl_ViewportIndex = uint(_131);',
                    'thread int* p = &_131; *p = 2;\n    out.gl_ViewportIndex = uint(_131);',
                ),
            ),
            (
                'nonzero_literal',
                VS_DIRECT_SUB.replace('gl_InstanceIndex - gl_BaseInstance', '1u'),
            ),
            (
                'mutated_gl_InstanceIndex',
                VS_DIRECT_SUB.replace(
                    'out.gl_ViewportIndex = gl_InstanceIndex - gl_BaseInstance;',
                    'gl_InstanceIndex = 1u;\n    out.gl_ViewportIndex = gl_InstanceIndex - gl_BaseInstance;',
                ),
            ),
            (
                'bitand_looser_bitor',
                VS_BITAND_ZERO.replace('gl_VertexIndex & 0u', 'gl_VertexIndex | gl_VertexIndex & 0u'),
            ),
        ]
        for label, bad_vs in cases:
            fs = FS_SIMPLE if 'm_inst' in bad_vs else FS_UV_ONLY
            with self.assertRaises(ValueError, msg=label) as ctx:
                dmsh_pcomp.compose(bad_vs, fs)
            self.assertIn('writes clip distances or a layer', str(ctx.exception), msg=label)

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'macOS Metal 4 GPU check')
    def test_macos_metal4_compile_and_gpu_equivalence_base_instance_7(self):
        import ios_metal

        with tempfile.TemporaryDirectory() as td:
            pc_msl, info = dmsh_pcomp.compose(VS_SMASH_VP, FS_SIMPLE)
            self.assertEqual(info['fconsts'], [])
            mp = Path(td) / 'smash_vp_pc.metal'
            mp.write_text(pc_msl)
            for cmd in (mac_metal(), ios_metal.METAL):
                r = subprocess.run(cmd + [str(mp), '-o', str(Path(td) / 'smash_vp.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, f'compile failed: {r.stderr[-2000:]}')

            libs = {}
            for tag, src in (('vs', VS_SMASH_VP), ('fs', FS_SIMPLE), ('pc', pc_msl)):
                src_p = Path(td) / f'smash_vp_{tag}.metal'
                air_p = Path(td) / f'smash_vp_{tag}.air'
                lib_p = Path(td) / f'smash_vp_{tag}.metallib'
                src_p.write_text(src)
                subprocess.run(mac_metal() + [str(src_p), '-o', str(air_p)], check=True)
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air_p), '-o', str(lib_p)], check=True)
                libs[tag] = str(lib_p)

            runner_m = Path(td) / 'gpu_eq_w29.m'
            runner_bin = Path(td) / 'gpu_eq_w29'
            runner_m.write_text(r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <simd/simd.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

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
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> libV = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
        id<MTLLibrary> libF = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]] error:&err];
        id<MTLLibrary> libP = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[3]]] error:&err];
        uint32_t W = 64, H = 64;

        MTLTextureDescriptor *td0 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        td0.storageMode = MTLStorageModeShared; td0.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex0 = [dev newTextureWithDescriptor:td0];
        float *srcPx = (float *)malloc(W * H * 16);
        for (uint32_t y = 0; y < H; y++) for (uint32_t x = 0; x < W; x++) {
            uint32_t i = y * W + x;
            srcPx[i*4+0] = (float)x / (float)W; srcPx[i*4+1] = (float)y / (float)H; srcPx[i*4+2] = 0.25f; srcPx[i*4+3] = 1.0f;
        }
        [tex0 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:srcPx bytesPerRow:W * 16];

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

        struct fs_args fargs = { tex0.gpuResourceID._impl, smp.gpuResourceID._impl };
        id<MTLBuffer> bArgs = [dev newBufferWithBytes:&fargs length:sizeof(fargs) options:MTLResourceStorageModeShared];

        MTLTextureDescriptor *tdC = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        tdC.storageMode = MTLStorageModeShared; tdC.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
        id<MTLTexture> texRef = [dev newTextureWithDescriptor:tdC];
        id<MTLTexture> texPC  = [dev newTextureWithDescriptor:tdC];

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
        dr.base_instance = 7;
        dr.count = 3;
        dr.bl[0].b = simd_make_uint4(0, 0, 15, 0);
        id<MTLBuffer> bDraw = [dev newBufferWithBytes:&dr length:sizeof(dr) options:MTLResourceStorageModeShared];

        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
        rp.colorAttachments[0].texture = texRef;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
        [re setRenderPipelineState:rpso];
        [re setFragmentBuffer:bArgs offset:0 atIndex:0];
        [re useResource:tex0 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:1 baseInstance:7];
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
        float maxErr = 0.f; uint32_t bad = 0;
        for (uint32_t i = 0; i < W * H * 4; i++) {
            float d = fabsf(refPx[i] - pcPx[i]);
            if (d > maxErr) maxErr = d;
            if (d > 1e-4f || isnan(d)) bad++;
        }
        printf("SMASH_VP maxErr=%.7g bad=%u r0=%.4f g0=%.4f\n", maxErr, bad, pcPx[0], pcPx[1]);
        return (bad == 0 && pcPx[0] > 0.4f && pcPx[1] > 0.4f) ? 0 : 3;
    }
}
''')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal', str(runner_m), '-o', str(runner_bin)], check=True)
            r = subprocess.run([str(runner_bin), libs['vs'], libs['fs'], libs['pc']], capture_output=True, text=True, check=True)
            out = r.stdout.strip()
            if out != 'NO_GPU':
                self.assertIn('SMASH_VP ', out)
                self.assertIn('bad=0', out)


if __name__ == '__main__':
    unittest.main()
