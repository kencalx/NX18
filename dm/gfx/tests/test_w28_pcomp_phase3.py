"""Wave 28 Track W28-C: dmsh_pcomp.py Pass-as-Compute Phase 3 tests.

Covers:
1. discard_fragment() + host dm_pool_mark residency bitset helper admitted (while keeping
   dm_pool_mark intact in the composed compute kernel) and strict refusal of real guest
   SSBO `device` writes, image `.write(`, `atomic_*_explicit`, and `.atomic_*(` even when
   dm_pool_mark is also present.
2. gl_SampleID ([[sample_id]] -> 0u) and get_sample_position(<arg>) -> float2(0.5f, 0.5f)
   under sampleCount == 1, including balanced nested expressions, meta['sample_id'] == True,
   and strict refusal when get_sample_position appears outside dm_body_main0.
3. macOS Metal 4 compilation and Apple Silicon GPU render-vs-compute equivalence test
   (gated on sys.platform == 'darwin') for BOTH discard_fragment + dm_pool_mark and
   gl_SampleID + get_sample_position(gl_SampleID).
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


VS_FULLSCREEN = '''#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

struct main0_out
{
    float2 m_uv [[user(locn0)]];
    float4 gl_Position [[position, invariant]];
};

vertex main0_out main0(uint gl_VertexIndex [[vertex_id]])
{
    main0_out out = {};
    float2 q = float2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out.gl_Position = float4(q * 2.0 - 1.0, 0.0, 1.0);
    out.m_uv = q;
    return out;
}
'''

FS_DISCARD_POOL_MARK = '''#include <metal_stdlib>
#include <simd/simd.h>
#include <metal_atomic>

using namespace metal;

constant bool dm_pool_mark_off [[function_constant(218)]];
constant bool dm_pool_mark_live = !is_function_constant_defined(dm_pool_mark_off) || !dm_pool_mark_off;
template<typename P> static inline __attribute__((always_inline)) uint dm_pool_mark(constant P* p, uint i)
{
    if (dm_pool_mark_live) {
        device uint* w = reinterpret_cast<device uint*>(p->seen) + (i >> 5);
        uint b = 1u << (i & 31u);
        if (!(*w & b)) atomic_fetch_or_explicit(reinterpret_cast<device atomic_uint*>(w), b, memory_order_relaxed);
    }
    return i;
}

struct spvPool_t0
{
    uint n;
    ulong seen;
    array<texture2d<float>, 1> e;
};

struct spvDescriptorSetBuffer0
{
    constant spvPool_t0* t0 [[id(0)]];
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
    uint idx = min(1u, spvDescriptorSet0.t0->n);
    float4 c = (&spvDescriptorSet0.t0->e[0])[dm_pool_mark(spvDescriptorSet0.t0, idx)].sample(spvDescriptorSet0.s0, in.m_uv);
    if (in.m_uv.x < 0.35 && in.m_uv.y < 0.65)
    {
        discard_fragment();
    }
    out.m_0 = float4(c.xy, in.m_uv.x, 1.0);
    return out;
}

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    return dm_body_main0(in, spvDescriptorSet0);
}
'''

FS_SAMPLE_ID_POS = '''#include <metal_stdlib>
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

fragment main0_out main0(main0_in in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]], float4 gl_FragCoord [[position]], uint gl_SampleID [[sample_id]], bool gl_FrontFacing [[front_facing]])
{
    main0_out out = {};
    gl_FragCoord.xy += get_sample_position(gl_SampleID) - 0.5;
    float2 sp = get_sample_position(uint(gl_SampleID + 0u));
    float sid = as_type<float>(gl_SampleID);
    float4 c = spvDescriptorSet0.t0.sample(spvDescriptorSet0.s0, in.m_uv);
    out.m_0 = float4(gl_FragCoord.x / 64.0, gl_FragCoord.y / 64.0, sp.x + sp.y + sid, c.x + (gl_FrontFacing ? 0.25 : 0.0));
    return out;
}
'''


def mac_metal():
    for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body:
        if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MAC_METAL' for t in n.targets):
            import dmsh_chain
            return eval(compile(ast.Expression(n.value), 'dmsh_build.py', 'eval'), {'dmsh_chain': dmsh_chain})
    raise AssertionError('no MAC_METAL in dmsh_build.py')


class W28PcompPhase3(unittest.TestCase):
    def test_discard_with_dm_pool_mark_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_FULLSCREEN, FS_DISCARD_POOL_MARK)
        self.assertEqual(info['colors'], 1)
        self.assertEqual(info['entry'], 'dm_pc')
        self.assertEqual(info['fconsts'], [218])
        # dm_pool_mark MUST remain intact in namespace dm_f so pool residency marking still executes.
        ns_f = msl[msl.index('namespace dm_f {'):msl.index('struct dm_pc_blend')]
        self.assertIn('uint dm_pool_mark(constant P* p, uint i)', ns_f)
        self.assertIn('dm_pool_mark(spvDescriptorSet0.t0, idx)', ns_f)
        self.assertIn('dm_qs((&spvDescriptorSet0.t0->e[0])[dm_pool_mark(spvDescriptorSet0.t0, idx)], spvDescriptorSet0.s0, in.m_uv)', ns_f)
        # discard_fragment lowered cleanly via dm_killed.
        self.assertIn('bool dm_killed = false;', msl)
        self.assertIn('dm_killed = true;', msl)
        self.assertIn('bool dm_pass = dm_cov && !dm_killed;', msl)
        self.assertNotIn('discard_fragment', msl)

    def test_discard_with_real_memory_writes_still_refused(self):
        # Negative controls: even when dm_pool_mark is present, any real guest SSBO/image/atomic write MUST be refused!
        cases = [
            (
                'device_ssbo_member',
                FS_DISCARD_POOL_MARK.replace(
                    '    sampler s0 [[id(1)]];',
                    '    sampler s0 [[id(1)]];\n    device uint* ssbo [[id(2)]];',
                ),
            ),
            (
                'device_local_ptr',
                FS_DISCARD_POOL_MARK.replace(
                    '    out.m_0 =',
                    '    device uint* p = reinterpret_cast<device uint*>(spvDescriptorSet0.t0->seen);\n    *p = 1u;\n    out.m_0 =',
                ),
            ),
            (
                'image_write',
                FS_DISCARD_POOL_MARK.replace(
                    '    out.m_0 =',
                    '    img.write(float4(1.0), uint2(0u));\n    out.m_0 =',
                ),
            ),
            (
                'atomic_explicit',
                FS_DISCARD_POOL_MARK.replace(
                    '    out.m_0 =',
                    '    atomic_fetch_add_explicit(counter, 1u, memory_order_relaxed);\n    out.m_0 =',
                ),
            ),
            (
                'texture_atomic',
                FS_DISCARD_POOL_MARK.replace(
                    '    out.m_0 =',
                    '    img.atomic_fetch_or(uint2(0u), 1u);\n    out.m_0 =',
                ),
            ),
            (
                'modified_pool_mark_spoof',
                FS_DISCARD_POOL_MARK.replace(
                    'atomic_fetch_or_explicit(reinterpret_cast<device atomic_uint*>(w), b, memory_order_relaxed);',
                    'atomic_fetch_add_explicit(reinterpret_cast<device atomic_uint*>(w), b, memory_order_relaxed);',
                ),
            ),
        ]
        for label, bad_fs in cases:
            with self.assertRaises(ValueError, msg=label) as ctx:
                dmsh_pcomp.compose(VS_FULLSCREEN, bad_fs)
            self.assertIn('discard_fragment with memory writes', str(ctx.exception), msg=label)

    def test_sample_id_and_get_sample_position_admitted(self):
        msl, info = dmsh_pcomp.compose(VS_FULLSCREEN, FS_SAMPLE_ID_POS)
        self.assertEqual(info['colors'], 1)
        self.assertTrue(info.get('sample_id'))
        self.assertIn('dm_f::dm_body_main0(dm_in, dm_fset, dm_fc, 0u, dm_front);', msl)
        ns_f = msl[msl.index('namespace dm_f {'):msl.index('struct dm_pc_blend')]
        self.assertNotIn('get_sample_position', ns_f)
        self.assertIn('gl_FragCoord.xy += float2(0.5f, 0.5f) - 0.5;', ns_f)
        self.assertIn('float2 sp = float2(0.5f, 0.5f);', ns_f)

    def test_get_sample_position_outside_body_refused(self):
        helper = 'static inline float2 bad_spos(uint s) { return get_sample_position(s); }\n\n'
        bad_fs = FS_SAMPLE_ID_POS.replace('fragment main0_out main0(', helper + 'fragment main0_out main0(')
        with self.assertRaises(ValueError) as ctx:
            dmsh_pcomp.compose(VS_FULLSCREEN, bad_fs)
        self.assertIn('get_sample_position outside dm_body_main0', str(ctx.exception))

    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'macOS Metal 4 GPU check')
    def test_macos_metal4_compile_and_gpu_equivalence(self):
        import ios_metal

        cases = [
            ('discard_pool_mark', VS_FULLSCREEN, FS_DISCARD_POOL_MARK),
            ('sample_id_pos', VS_FULLSCREEN, FS_SAMPLE_ID_POS),
        ]
        with tempfile.TemporaryDirectory() as td:
            libs = {}
            for name, vs_s, fs_s in cases:
                pc_msl, _ = dmsh_pcomp.compose(vs_s, fs_s)
                mp = Path(td) / f'{name}_pc.metal'
                mp.write_text(pc_msl)
                for cmd in (mac_metal(), ios_metal.METAL):
                    r = subprocess.run(cmd + [str(mp), '-o', str(Path(td) / f'{name}.air')], capture_output=True, text=True)
                    self.assertEqual(r.returncode, 0, f'{name} failed: {r.stderr[-2000:]}')
                for tag, src in (('vs', vs_s), ('fs', fs_s), ('pc', pc_msl)):
                    src_p = Path(td) / f'{name}_{tag}.metal'
                    air_p = Path(td) / f'{name}_{tag}.air'
                    lib_p = Path(td) / f'{name}_{tag}.metallib'
                    src_p.write_text(src)
                    subprocess.run(mac_metal() + [str(src_p), '-o', str(air_p)], check=True)
                    subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(air_p), '-o', str(lib_p)], check=True)
                    libs[f'{name}_{tag}'] = str(lib_p)

            runner_m = Path(td) / 'gpu_eq_w28.m'
            runner_bin = Path(td) / 'gpu_eq_w28'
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
struct spvPool_host {
    uint32_t n;
    uint32_t _pad;
    uint64_t seen;
    uint64_t e[2];
};
struct fs_args_pool { uint64_t t0_ptr; uint64_t s0; };
struct fs_args_sid  { uint64_t t0; uint64_t s0; };

static int run_pair_pool(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *pV, const char *pF, const char *pP) {
    NSError *err = nil;
    id<MTLLibrary> libV = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pV]] error:&err];
    id<MTLLibrary> libF = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pF]] error:&err];
    id<MTLLibrary> libP = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pP]] error:&err];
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

    uint32_t zeroWords[4] = {0, 0, 0, 0};
    id<MTLBuffer> bSeenRef = [dev newBufferWithBytes:zeroWords length:sizeof(zeroWords) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bSeenPC  = [dev newBufferWithBytes:zeroWords length:sizeof(zeroWords) options:MTLResourceStorageModeShared];

    struct spvPool_host poolRef = { 1, 0, bSeenRef.gpuAddress, { tex0.gpuResourceID._impl, tex0.gpuResourceID._impl } };
    struct spvPool_host poolPC  = { 1, 0, bSeenPC.gpuAddress,  { tex0.gpuResourceID._impl, tex0.gpuResourceID._impl } };
    id<MTLBuffer> bPoolRef = [dev newBufferWithBytes:&poolRef length:sizeof(poolRef) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bPoolPC  = [dev newBufferWithBytes:&poolPC  length:sizeof(poolPC)  options:MTLResourceStorageModeShared];

    struct fs_args_pool fRef = { bPoolRef.gpuAddress, smp.gpuResourceID._impl };
    struct fs_args_pool fPC  = { bPoolPC.gpuAddress,  smp.gpuResourceID._impl };
    id<MTLBuffer> bArgsRef = [dev newBufferWithBytes:&fRef length:sizeof(fRef) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bArgsPC  = [dev newBufferWithBytes:&fPC  length:sizeof(fPC)  options:MTLResourceStorageModeShared];

    MTLTextureDescriptor *tdC = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
    tdC.storageMode = MTLStorageModeShared; tdC.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    id<MTLTexture> texRef = [dev newTextureWithDescriptor:tdC];
    id<MTLTexture> texPC  = [dev newTextureWithDescriptor:tdC];

    float *initPx = (float *)malloc(W * H * 16);
    for (uint32_t i = 0; i < W * H; i++) {
        initPx[i*4+0] = 0.125f; initPx[i*4+1] = 0.25f; initPx[i*4+2] = 0.375f; initPx[i*4+3] = 0.5f;
    }
    [texPC replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:initPx bytesPerRow:W * 16];

    MTLTextureDescriptor *tdD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
    tdD.storageMode = MTLStorageModeShared; tdD.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> texD = [dev newTextureWithDescriptor:tdD];

    MTLFunctionConstantValues *fcv = [MTLFunctionConstantValues new];
    bool markOff = false;
    [fcv setConstantValue:&markOff type:MTLDataTypeBool atIndex:218];
    id<MTLFunction> fnF = [libF newFunctionWithName:@"main0" constantValues:fcv error:&err];
    id<MTLFunction> fnP = [libP newFunctionWithName:@"dm_pc" constantValues:fcv error:&err];
    if (!fnF || !fnP) { fprintf(stderr, "POOL FN err: %s\n", err.localizedDescription.UTF8String); return 2; }
    MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
    rpd.vertexFunction = [libV newFunctionWithName:@"main0"];
    rpd.fragmentFunction = fnF;
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
    id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
    id<MTLComputePipelineState> cpso = [dev newComputePipelineStateWithFunction:fnP error:&err];
    if (!rpso || !cpso) { fprintf(stderr, "POOL PSO err: %s\n", err.localizedDescription.UTF8String); return 2; }

    struct dm_pc_draw dr = {0};
    dr.vp = simd_make_float4(0.f, 0.f, (float)W, (float)H);
    dr.dr = simd_make_float2(0.f, 1.f);
    dr.rect = simd_make_uint4(0, 0, W, H);
    dr.base = simd_make_uint2(0, 0);
    dr.count = 3;
    dr.bl[0].b = simd_make_uint4(0, 0, 15, 0);
    id<MTLBuffer> bDraw = [dev newBufferWithBytes:&dr length:sizeof(dr) options:MTLResourceStorageModeShared];

    id<MTLCommandBuffer> cb = [q commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
    rp.colorAttachments[0].texture = texRef;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.125, 0.25, 0.375, 0.5);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
    [re setRenderPipelineState:rpso];
    [re setFragmentBuffer:bArgsRef offset:0 atIndex:0];
    [re useResource:bPoolRef usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    [re useResource:bSeenRef usage:MTLResourceUsageRead | MTLResourceUsageWrite stages:MTLRenderStageFragment];
    [re useResource:tex0 usage:MTLResourceUsageRead stages:MTLRenderStageFragment];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];

    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:cpso];
    [ce setBuffer:bArgsPC offset:0 atIndex:13];
    [ce setBuffer:bDraw offset:0 atIndex:12];
    [ce setTexture:texPC atIndex:0];
    [ce setTexture:texPC atIndex:8];
    [ce setTexture:texD atIndex:16];
    [ce useResource:bPoolPC usage:MTLResourceUsageRead];
    [ce useResource:bSeenPC usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    [ce useResource:tex0 usage:MTLResourceUsageRead];
    [ce dispatchThreadgroups:MTLSizeMake(W / 8, H / 8, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];

    [cb commit]; [cb waitUntilCompleted];
    float *refPx = (float *)malloc(W * H * 16), *pcPx = (float *)malloc(W * H * 16);
    [texRef getBytes:refPx bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    [texPC  getBytes:pcPx  bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    float maxErr = 0.f; uint32_t bad = 0, killed = 0, kept = 0;
    for (uint32_t i = 0; i < W * H; i++) {
        int isKill = fabsf(refPx[i*4+0] - 0.125f) < 1e-4f && fabsf(refPx[i*4+3] - 0.5f) < 1e-4f;
        if (isKill) killed++; else kept++;
        for (uint32_t c = 0; c < 4; c++) {
            float d = fabsf(refPx[i*4+c] - pcPx[i*4+c]);
            if (d > maxErr) maxErr = d;
            if (d > 1e-4f || isnan(d)) bad++;
        }
    }
    uint32_t seenRef = ((uint32_t *)bSeenRef.contents)[0];
    uint32_t seenPC  = ((uint32_t *)bSeenPC.contents)[0];
    printf("POOL maxErr=%.7g bad=%u killed=%u kept=%u seenRef=%u seenPC=%u\n", maxErr, bad, killed, kept, seenRef, seenPC);
    return (bad == 0 && killed > 0 && kept > 0 && seenRef == 2u && seenPC == 2u) ? 0 : 3;
}

static int run_pair_sid(id<MTLDevice> dev, id<MTLCommandQueue> q, const char *pV, const char *pF, const char *pP) {
    NSError *err = nil;
    id<MTLLibrary> libV = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pV]] error:&err];
    id<MTLLibrary> libF = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pF]] error:&err];
    id<MTLLibrary> libP = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:pP]] error:&err];
    uint32_t W = 64, H = 64;

    MTLTextureDescriptor *td0 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
    td0.storageMode = MTLStorageModeShared; td0.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex0 = [dev newTextureWithDescriptor:td0];
    float *srcPx = (float *)malloc(W * H * 16);
    for (uint32_t y = 0; y < H; y++) for (uint32_t x = 0; x < W; x++) {
        uint32_t i = y * W + x;
        srcPx[i*4+0] = (float)(x + y) / (float)(W + H); srcPx[i*4+1] = 0.5f; srcPx[i*4+2] = 0.25f; srcPx[i*4+3] = 1.0f;
    }
    [tex0 replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:srcPx bytesPerRow:W * 16];

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

    struct fs_args_sid fargs = { tex0.gpuResourceID._impl, smp.gpuResourceID._impl };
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
    if (!rpso || !cpso) { fprintf(stderr, "SID PSO err: %s\n", err.localizedDescription.UTF8String); return 4; }

    struct dm_pc_draw dr = {0};
    dr.vp = simd_make_float4(0.f, 0.f, (float)W, (float)H);
    dr.dr = simd_make_float2(0.f, 1.f);
    dr.rect = simd_make_uint4(0, 0, W, H);
    dr.base = simd_make_uint2(0, 0);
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
    float maxErr = 0.f; uint32_t bad = 0;
    for (uint32_t i = 0; i < W * H * 4; i++) {
        float d = fabsf(refPx[i] - pcPx[i]);
        if (d > maxErr) maxErr = d;
        if (d > 1e-4f || isnan(d)) bad++;
    }
    printf("SID maxErr=%.7g bad=%u\n", maxErr, bad);
    return bad == 0 ? 0 : 5;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("NO_GPU\n"); return 0; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        int rc1 = run_pair_pool(dev, q, argv[1], argv[2], argv[3]);
        int rc2 = run_pair_sid(dev, q, argv[4], argv[5], argv[6]);
        return (rc1 != 0) ? rc1 : rc2;
    }
}
''')
            subprocess.run(['clang', '-O2', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'Metal', str(runner_m), '-o', str(runner_bin)], check=True)
            r = subprocess.run(
                [
                    str(runner_bin),
                    libs['discard_pool_mark_vs'], libs['discard_pool_mark_fs'], libs['discard_pool_mark_pc'],
                    libs['sample_id_pos_vs'], libs['sample_id_pos_fs'], libs['sample_id_pos_pc'],
                ],
                capture_output=True, text=True, check=True,
            )
            out = r.stdout.strip()
            if out != 'NO_GPU':
                self.assertIn('POOL ', out)
                self.assertIn('SID ', out)
                self.assertIn('seenRef=2 seenPC=2', out)
                self.assertNotIn('bad=', out.replace('bad=0', ''))


if __name__ == '__main__':
    unittest.main()
