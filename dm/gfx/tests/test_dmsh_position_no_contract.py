"""dmsh_rewrite.position_no_contract: disable Clang front-end C-statement FMA contraction on
shaders with [[position, invariant]] (vertex, domain, geometry-reader and mesh shaders).

Apple's -fpreserve-invariance strips reassoc and contract from LLVM IR feeding [[invariant]]
outputs, but Clang's default -ffp-contract=on lowers `a * b + c` within one C statement to
@llvm.fmuladd.f32 before that pass runs. Because SPIRV-Cross inlines single-use SSA values and
splits multi-use ones differently across pre-pass and EQUAL-depth BasePass vertex shaders,
emitting `#pragma clang fp contract(off)` after `using namespace metal;` keeps unfused Maxwell
FMUL+FADD unfused while preserving explicit fma() calls from real FFMA instructions.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
IOS_TOOLS = Path(__file__).resolve().parents[2] / 'ios/tools'
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(IOS_TOOLS))

import dmsh_entry     # noqa: E402
import dmsh_geometry  # noqa: E402
import dmsh_mesh      # noqa: E402
import dmsh_pcomp     # noqa: E402
import dmsh_pull      # noqa: E402
import dmsh_rewrite   # noqa: E402
import dmsh_side      # noqa: E402
import dmsh_vin       # noqa: E402


VS_SPLIT = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _16
{
    float4 _m0[8];
};

struct spvDescriptorSetBuffer0
{
    constant _16* vp_c3 [[id(0)]];
};

struct main0_out
{
    float4 m_1 [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
};

struct main0_in
{
    float4 m_0 [[attribute(0)]];
};

vertex main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float _1 = in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].x;
    float _2 = in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].x;
    float _3 = _1 + _2;
    float _4 = in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].x;
    float _5 = _3 + _4;
    float _6 = _5 + (*spvDescriptorSet0.vp_c3)._m0[3].x;
    float _7 = in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].y;
    float _8 = in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].y;
    float _9 = _7 + _8;
    float _10 = in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].y;
    float _11 = _9 + _10;
    float _12 = _11 + (*spvDescriptorSet0.vp_c3)._m0[3].y;
    float _13 = in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].z;
    float _14 = in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].z;
    float _15 = _13 + _14;
    float _16_ = in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].z;
    float _17 = _15 + _16_;
    float _18 = _17 + (*spvDescriptorSet0.vp_c3)._m0[3].z;
    float _19 = in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].w;
    float _20 = in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].w;
    float _21 = _19 + _20;
    float _22 = in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].w;
    float _23 = _21 + _22;
    float _24 = _23 + (*spvDescriptorSet0.vp_c3)._m0[3].w;
    out.m_1 = fma(in.m_0, (*spvDescriptorSet0.vp_c3)._m0[4], (*spvDescriptorSet0.vp_c3)._m0[5]);
    out.gl_Position = float4(_6, _12, _18, _24);
    return out;
}
'''

VS_INLINE = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _16
{
    float4 _m0[8];
};

struct spvDescriptorSetBuffer0
{
    constant _16* vp_c3 [[id(0)]];
};

struct main0_out
{
    float4 m_1 [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
};

struct main0_in
{
    float4 m_0 [[attribute(0)]];
};

vertex main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    main0_out out = {};
    float _6 = (((in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].x) + (in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].x)) + (in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].x)) + (*spvDescriptorSet0.vp_c3)._m0[3].x;
    float _12 = (((in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].y) + (in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].y)) + (in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].y)) + (*spvDescriptorSet0.vp_c3)._m0[3].y;
    float _18 = (((in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].z) + (in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].z)) + (in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].z)) + (*spvDescriptorSet0.vp_c3)._m0[3].z;
    float _24 = (((in.m_0.y * (*spvDescriptorSet0.vp_c3)._m0[1].w) + (in.m_0.x * (*spvDescriptorSet0.vp_c3)._m0[0].w)) + (in.m_0.z * (*spvDescriptorSet0.vp_c3)._m0[2].w)) + (*spvDescriptorSet0.vp_c3)._m0[3].w;
    out.m_1 = fma(in.m_0, (*spvDescriptorSet0.vp_c3)._m0[4], (*spvDescriptorSet0.vp_c3)._m0[5]);
    out.gl_Position = float4(_6, _12, _18, _24);
    return out;
}
'''

FS_PLAIN = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _16
{
    float4 _m0[4];
};

struct spvDescriptorSetBuffer0
{
    constant _16* fp_c3 [[id(0)]];
};

struct main0_in
{
    float4 m_1 [[user(locn0)]];
};

struct main0_out
{
    float4 m_0 [[color(0)]];
};

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]])
{
    main0_out out = {};
    out.m_0 = in.m_1 * (*spvDescriptorSet0.fp_c3)._m0[0] + gl_FragCoord;
    return out;
}
'''

CS_PLAIN = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

kernel void main0(device float4* dst [[buffer(0)]], uint gid [[thread_position_in_grid]])
{
    dst[gid] = dst[gid] * 2.0f + 1.0f;
}
'''

MESH_STAGE = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct dm_vertex_t {
    float4 position [[position, invariant]];
};
'''

GS_LEAN = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct _v { float _m0[16]; };
struct _g { uint _m0[16]; };
struct spvDescriptorSetBuffer0 {
    device _v* vertex_output [[id(0)]];
    device _g* geometry_vb_output [[id(1)]];
    device _g* geometry_ib_output [[id(2)]];
};

kernel void main0(constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], uint3 gl_GlobalInvocationID [[thread_position_in_grid]])
{
    uint _10 = gl_GlobalInvocationID.x;
    float x = (*spvDescriptorSet0.vertex_output)._m0[_10 * 3u];
    uint m = (x > 0.0f) ? 1u : 0u;
    (*spvDescriptorSet0.geometry_vb_output)._m0[_10] = m;
    (*spvDescriptorSet0.geometry_ib_output)._m0[_10] = 0u;
}
'''


class PositionNoContract(unittest.TestCase):
    def test_vertex_and_mesh_insertion_and_idempotency(self):
        out = dmsh_rewrite.position_no_contract(VS_INLINE)
        self.assertIn('using namespace metal;\n#pragma clang fp contract(off)\n', out)
        self.assertEqual(out.count('#pragma clang fp contract(off)'), 1)
        self.assertEqual(dmsh_rewrite.position_no_contract(out), out)

        mesh_out = dmsh_rewrite.position_no_contract(MESH_STAGE)
        self.assertIn('using namespace metal;\n#pragma clang fp contract(off)\n', mesh_out)
        self.assertEqual(mesh_out.count('#pragma clang fp contract(off)'), 1)

    def test_fragment_and_compute_untouched(self):
        self.assertIs(dmsh_rewrite.position_no_contract(FS_PLAIN), FS_PLAIN)
        self.assertIs(dmsh_rewrite.position_no_contract(CS_PLAIN), CS_PLAIN)

    def test_missing_namespace_raises(self):
        bad = 'struct main0_out { float4 gl_Position [[position, invariant]]; };\n'
        with self.assertRaises(ValueError):
            dmsh_rewrite.position_no_contract(bad)

    def test_downstream_variants_and_composers(self):
        vs = dmsh_rewrite.position_no_contract(VS_INLINE)
        _, full = dmsh_entry.vs_depth(vs)
        full_cap = full + dmsh_geometry.capture(vs)

        pulled, pinfo = dmsh_pull.variant(full_cap)
        self.assertIsInstance(pinfo, dict)
        self.assertIn('#pragma clang fp contract(off)\n', pulled)

        shadowed, _ = dmsh_vin.variant(full_cap)
        unit, _, _ = dmsh_side.vs_unit(full_cap, pulled, shadowed)
        self.assertEqual(unit.count('#pragma clang fp contract(off)'), 1)

        mesh_msl = dmsh_mesh.compose(full_cap, GS_LEAN, [0])
        self.assertIn('using namespace metal;\n#pragma clang fp contract(off)\nnamespace dm_v {', mesh_msl)
        self.assertEqual(mesh_msl.count('#pragma clang fp contract(off)'), 1)

        pc_msl, _ = dmsh_pcomp.compose(full_cap, FS_PLAIN)
        self.assertEqual(pc_msl.count('#pragma clang fp contract(off)'), 1)
        self.assertRegex(pc_msl, r'static inline main0_out dm_vs\([^\n]*\)\n\{\n    #pragma clang fp contract\(off\)\n')
        ns_v = pc_msl[pc_msl.index('namespace dm_v {'):pc_msl.index('namespace dm_f {')]
        ns_f = pc_msl[pc_msl.index('namespace dm_f {'):]
        self.assertNotRegex(ns_v, r'(?m)^#pragma clang fp')
        self.assertNotIn('#pragma clang fp', ns_f)

    @unittest.skipUnless(shutil.which('xcrun'), 'Metal compiler requires macOS xcrun')
    def test_metal_ir_and_gpu_depth_equal(self):
        import ios_metal
        vs_a = dmsh_rewrite.position_no_contract(VS_SPLIT)
        vs_b = dmsh_rewrite.position_no_contract(VS_INLINE)
        _, full_a = dmsh_entry.vs_depth(vs_a)
        _, full_b = dmsh_entry.vs_depth(vs_b)
        pc_msl, _ = dmsh_pcomp.compose(full_b, FS_PLAIN)

        with tempfile.TemporaryDirectory() as td:
            for name, src in (('split', full_a), ('inline', full_b)):
                mp = os.path.join(td, f'{name}.metal')
                Path(mp).write_text(src)
                for sdk, flags in (
                    ('macosx', ['-O1', '-mmacosx-version-min=27.2', '-std=metal4.1', '-fpreserve-invariance', '-fwrapv']),
                    ('iphoneos', [a for a in ios_metal.METAL[4:] if a != '-c']),
                ):
                    ll = os.path.join(td, f'{name}_{sdk}.ll')
                    subprocess.run(['xcrun', '-sdk', sdk, 'metal', '-S', '-emit-llvm', *flags, mp, '-o', ll], check=True)
                    ir = Path(ll).read_text()
                    self.assertNotIn('@llvm.fmuladd', ir, f'{name} ({sdk}) still contracted')
                    self.assertIn('@air.fma.f32', ir, f'{name} ({sdk}) lost explicit fma()')

            pc_p = os.path.join(td, 'pc.metal')
            Path(pc_p).write_text(pc_msl)
            for sdk, flags in (
                ('macosx', ['-O1', '-mmacosx-version-min=27.2', '-std=metal4.1', '-fpreserve-invariance', '-fwrapv']),
                ('iphoneos', [a for a in ios_metal.METAL[4:] if a != '-c']),
            ):
                air = os.path.join(td, f'pc_{sdk}.air')
                subprocess.run(['xcrun', '-sdk', sdk, 'metal', '-c', *flags, pc_p, '-o', air], check=True)

            # Real GPU DEPTH_EQUAL test: without position_no_contract fails pixels; with it passes 100%
            runner_m = os.path.join(td, 'gpu_test.m')
            runner_bin = os.path.join(td, 'gpu_test')
            Path(runner_m).write_text(r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("NO_GPU\n"); return 0; }
        NSError *err = nil;
        id<MTLLibrary> libA = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
        id<MTLLibrary> libB = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]] error:&err];
        id<MTLLibrary> libFS = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nfragment float4 fs_w() { return float4(1.0); }\n" options:nil error:&err];
        uint32_t W = 256, H = 256;
        MTLTextureDescriptor *tdD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
        tdD.storageMode = MTLStorageModePrivate; tdD.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> texD = [dev newTextureWithDescriptor:tdD];
        MTLTextureDescriptor *tdC = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        tdC.storageMode = MTLStorageModeShared; tdC.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> texC = [dev newTextureWithDescriptor:tdC], texR = [dev newTextureWithDescriptor:tdC];
        MTLVertexDescriptor *vd = [MTLVertexDescriptor new];
        vd.attributes[0].format = MTLVertexFormatFloat4; vd.attributes[0].offset = 0; vd.attributes[0].bufferIndex = 1;
        vd.layouts[1].stride = 16;
        MTLRenderPipelineDescriptor *p1 = [MTLRenderPipelineDescriptor new];
        p1.vertexFunction = [libA newFunctionWithName:@"main0_z"]; p1.vertexDescriptor = vd; p1.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> pso1 = [dev newRenderPipelineStateWithDescriptor:p1 error:&err];
        MTLRenderPipelineDescriptor *p2 = [MTLRenderPipelineDescriptor new];
        p2.vertexFunction = [libB newFunctionWithName:@"main0_z"]; p2.fragmentFunction = [libFS newFunctionWithName:@"fs_w"];
        p2.vertexDescriptor = vd; p2.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; p2.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        id<MTLRenderPipelineState> pso2 = [dev newRenderPipelineStateWithDescriptor:p2 error:&err];
        MTLDepthStencilDescriptor *d1 = [MTLDepthStencilDescriptor new]; d1.depthCompareFunction = MTLCompareFunctionGreaterEqual; d1.depthWriteEnabled = YES;
        MTLDepthStencilDescriptor *d2 = [MTLDepthStencilDescriptor new]; d2.depthCompareFunction = MTLCompareFunctionEqual; d2.depthWriteEnabled = NO;
        MTLDepthStencilDescriptor *dR = [MTLDepthStencilDescriptor new]; dR.depthCompareFunction = MTLCompareFunctionAlways; dR.depthWriteEnabled = NO;
        id<MTLDepthStencilState> s1 = [dev newDepthStencilStateWithDescriptor:d1], s2 = [dev newDepthStencilStateWithDescriptor:d2], sR = [dev newDepthStencilStateWithDescriptor:dR];
        id<MTLBuffer> bC3 = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        float *c3 = (float *)bC3.contents;
        c3[0] = 1.2990381f; c3[1] = -0.1830127f; c3[2] = 0.0012345f; c3[3] = 0.3535534f;
        c3[4] = 0.2165063f; c3[5] = 2.2123456f;  c3[6] = -0.002345f; c3[7] = 0.6123724f;
        c3[8] = -0.112345f; c3[9] = 0.3123456f;  c3[10] = -0.004567f; c3[11] = 0.7071068f;
        c3[12] = 12.34567f; c3[13] = -7.654321f; c3[14] = 10.0f; c3[15] = 150.2345f;
        uint64_t addr = bC3.gpuAddress;
        id<MTLBuffer> bD = [dev newBufferWithBytes:&addr length:8 options:MTLResourceStorageModeShared];
        int N = 32, nv = N * N * 6;
        id<MTLBuffer> bV = [dev newBufferWithLength:nv * 16 options:MTLResourceStorageModeShared];
        float *vp = (float *)bV.contents; int k = 0;
        for (int gy = 0; gy < N; gy++) for (int gx = 0; gx < N; gx++) {
            float x0 = -80.f + 160.f*gx/N, x1 = -80.f + 160.f*(gx+1)/N, y0 = -80.f + 160.f*gy/N, y1 = -80.f + 160.f*(gy+1)/N;
            float z00 = 5.f*sinf(x0*0.13f+y0*0.17f), z10 = 5.f*sinf(x1*0.13f+y0*0.17f), z01 = 5.f*sinf(x0*0.13f+y1*0.17f), z11 = 5.f*sinf(x1*0.13f+y1*0.17f);
            float q[6][4] = {{x0,y0,z00,1},{x1,y0,z10,1},{x0,y1,z01,1},{x1,y0,z10,1},{x1,y1,z11,1},{x0,y1,z01,1}};
            memcpy(&vp[k*4], q, sizeof(q)); k += 6;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp1 = [MTLRenderPassDescriptor new];
        rp1.depthAttachment.texture = texD; rp1.depthAttachment.loadAction = MTLLoadActionClear; rp1.depthAttachment.clearDepth = 0.0; rp1.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e1 = [cb renderCommandEncoderWithDescriptor:rp1];
        [e1 setRenderPipelineState:pso1]; [e1 setDepthStencilState:s1]; [e1 useResource:bC3 usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        [e1 setVertexBuffer:bD offset:0 atIndex:0]; [e1 setVertexBuffer:bV offset:0 atIndex:1]; [e1 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nv]; [e1 endEncoding];
        MTLRenderPassDescriptor *rpR = [MTLRenderPassDescriptor new];
        rpR.colorAttachments[0].texture = texR; rpR.colorAttachments[0].loadAction = MTLLoadActionClear; rpR.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpR.depthAttachment.texture = texD; rpR.depthAttachment.loadAction = MTLLoadActionLoad; rpR.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> eR = [cb renderCommandEncoderWithDescriptor:rpR];
        [eR setRenderPipelineState:pso2]; [eR setDepthStencilState:sR]; [eR useResource:bC3 usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        [eR setVertexBuffer:bD offset:0 atIndex:0]; [eR setVertexBuffer:bV offset:0 atIndex:1]; [eR drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nv]; [eR endEncoding];
        MTLRenderPassDescriptor *rp2 = [MTLRenderPassDescriptor new];
        rp2.colorAttachments[0].texture = texC; rp2.colorAttachments[0].loadAction = MTLLoadActionClear; rp2.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp2.depthAttachment.texture = texD; rp2.depthAttachment.loadAction = MTLLoadActionLoad; rp2.depthAttachment.storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e2 = [cb renderCommandEncoderWithDescriptor:rp2];
        [e2 setRenderPipelineState:pso2]; [e2 setDepthStencilState:s2]; [e2 useResource:bC3 usage:MTLResourceUsageRead stages:MTLRenderStageVertex];
        [e2 setVertexBuffer:bD offset:0 atIndex:0]; [e2 setVertexBuffer:bV offset:0 atIndex:1]; [e2 drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:nv]; [e2 endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        uint8_t *px = (uint8_t *)malloc(W*H*4), *rf = (uint8_t *)malloc(W*H*4);
        [texC getBytes:px bytesPerRow:W*4 fromRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0];
        [texR getBytes:rf bytesPerRow:W*4 fromRegion:MTLRegionMake2D(0,0,W,H) mipmapLevel:0];
        uint32_t cov = 0, fail = 0;
        for (uint32_t i = 0; i < W*H; i++) if (rf[i*4] > 128) { cov++; if (px[i*4] <= 128) fail++; }
        printf("%u %u\n", cov, fail);
    }
    return 0;
}
''')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal', runner_m, '-o', runner_bin], check=True)
            def run_pair(src_a, src_b, tag):
                libs = []
                for nm, sc in (('a', src_a), ('b', src_b)):
                    mp = os.path.join(td, f'{tag}_{nm}.metal')
                    air = os.path.join(td, f'{tag}_{nm}.air')
                    lib = os.path.join(td, f'{tag}_{nm}.metallib')
                    Path(mp).write_text(sc)
                    subprocess.run(['xcrun', '-sdk', 'macosx', 'metal', '-c', '-O1', '-mmacosx-version-min=27.2', '-std=metal4.1', '-fpreserve-invariance', '-fwrapv', mp, '-o', air], check=True)
                    subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', air, '-o', lib], check=True)
                    libs.append(lib)
                out = subprocess.run([runner_bin, libs[0], libs[1]], capture_output=True, text=True, check=True).stdout.strip()
                if out == 'NO_GPU':
                    return None
                cov, fail = map(int, out.split())
                return cov, fail

            raw = run_pair(dmsh_entry.vs_depth(VS_SPLIT)[1], dmsh_entry.vs_depth(VS_INLINE)[1], 'raw')
            if raw is not None:
                self.assertGreater(raw[0], 1000)
                self.assertGreater(raw[1], 0, 'unpatched pair should exhibit DEPTH_EQUAL contraction failures')
                fixed = run_pair(full_a, full_b, 'fixed')
                self.assertEqual(fixed[0], raw[0])
                self.assertEqual(fixed[1], 0, f'patched pair still failed {fixed[1]}/{fixed[0]} DEPTH_EQUAL pixels')


if __name__ == '__main__':
    unittest.main()
