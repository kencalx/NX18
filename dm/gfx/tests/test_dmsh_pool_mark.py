"""The pool read marks' function constant (dmsh_reflect.py POOL_MARK, dmsh_abi.h DMSH_POOL_MARK_FC; upstream c0fdbda57 part 1). A read of a texture pool marks its ID in a bitmap with
a store, and a fragment shader that may store loses hidden surface removal on Apple's GPUs and, when it discards, its early depth test. dm_pool_mark_off = true compiles the mark out
for the frames whose reads the host does not need (nvn_mtl.m pm_tick).

Without a GPU: the rewrite declares the constant and keeps the mark behind it, the early depth test rule still reads the shader without the mark (the host's own store).
With DMSH_TEST_GPU=1 on a Mac: a pool pixel shader rewritten by pool_arrays, its pipelines built through MTL4Compiler with the constant undefined (every pipeline before the switch),
false (negative control) and true, draws 32 full-screen layers at 1024x1024:
  - the same pixels in every case, the bitmap's bits set with the marks and untouched without them;
  - opaque layers back to front (the rewrite gives the shader [[early_fragment_tests]]): without the marks hidden surface removal shades the nearest layer only, so the pass takes a
    fraction of the time with them; a shader with no pool read at all takes about as long as the one without marks;
  - a discarding shader front to back (late depth test with the mark's store): without the marks the far layers fail the early test.
Run with DMSH_TEST_GPU=1 python3 dm/gfx/tests/test_dmsh_pool_mark.py (the times go to stderr)."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_abi as abi   # noqa: E402
import dmsh_reflect   # noqa: E402

LAYERS, SIZE = 32, 1024

SRC = '''#include <metal_stdlib>
using namespace metal;
struct spvDescriptorSetBuffer0
{
    array<texture2d<float>, 1048576> fp_t2d_cb0_40000000 [[id(0)]];
};
struct VOut { float4 p [[position]]; float2 uv [[user(locn0)]]; };
// A full-screen triangle per instance, at depth z(i): back to front (the later nearer) or front to back
vertex VOut vs(uint vid [[vertex_id]], uint iid [[instance_id]], constant uint2& lf [[buffer(1)]])
{
    float2 q = float2((vid << 1) & 2, vid & 2);
    float t = (float(iid) + 0.5) / float(lf.x);
    VOut o; o.p = float4(q * 2.0 - 1.0, lf.y ? t : 1.0 - t, 1.0); o.uv = q * 0.5; return o;
}
struct main0_out { float4 c [[color(0)]]; };
fragment main0_out main0(VOut in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    constexpr sampler s(filter::nearest);
    main0_out out = {};
    float4 c = READ;
    for (int i = 0; i < 96; i++) c = fract(c * 1.37 + 0.11);
    DISCARD
    out.c = c;
    return out;
}
'''
POOL_READ = 'spvDescriptorSet0.fp_t2d_cb0_40000000[uint(in.p.x) & 3u].sample(s, in.uv)'
# The control without a pool read: the same arithmetic on a constant colour, no store at all
NO_POOL = SRC.replace('    array<texture2d<float>, 1048576> fp_t2d_cb0_40000000 [[id(0)]];\n', '    constant float4* dm_none [[id(0)]];\n')


def shader(discard, pool=True):
    src = (SRC if pool else NO_POOL).replace('READ', POOL_READ if pool else 'float4(0.25, 0.5, 0.75, 1.0)')
    src = src.replace('DISCARD', 'if (c.x > 2.0) discard_fragment();' if discard else '')
    return dmsh_reflect.pool_arrays(src) if pool else src


class Rewrite(unittest.TestCase):
    def test_constant_and_guard(self):
        mark = dmsh_reflect.POOL_MARK
        self.assertIn(f'constant bool dm_pool_mark_off [[function_constant({abi.POOL_MARK_FC})]];', mark)
        self.assertEqual(abi.POOL_MARK_FC, 218)
        self.assertIn('constant bool dm_pool_mark_live = !is_function_constant_defined(dm_pool_mark_off) || !dm_pool_mark_off;', mark)   # undefined: marks as before
        body = mark[mark.index('{', mark.index('dm_pool_mark(constant P* p')):]
        self.assertLess(body.index('if (dm_pool_mark_live) {'), body.index('atomic_fetch_or_explicit'))   # the load and the OR are behind it
        self.assertLess(body.index('if (dm_pool_mark_live) {'), body.index('device uint* w'))
        self.assertIn('return i;', body)

    def test_rewritten_shader(self):
        out = shader(False)
        self.assertEqual(out.count('function_constant(218)'), 1)
        self.assertLess(out.index('dm_pool_mark_off'), out.index('struct spvPool_'))
        self.assertIn('[[early_fragment_tests]] fragment main0_out main0(', out)   # the mark is the only store: early, as before
        self.assertNotIn('early_fragment_tests', shader(True))   # a discard keeps its late test (the mark's store then costs the early one, which the constant gives back)
        self.assertNotIn('dm_pool_mark', shader(False, pool=False))   # negative control: no pool read, no mark, no constant

    def test_dedup_repeated_pool_marks(self):
        dup_read = ('uint _10 = uint(in.p.x) & 3u;\n'
                    '    float4 c = spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv)'
                    ' + spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv + 0.1)'
                    ' + spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv + 0.2)')
        src = SRC.replace('float4 c = READ;', dup_read + ';').replace('DISCARD', '')
        out = dmsh_reflect.pool_arrays(src)
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        self.assertEqual(out.count('dm_pm_0 == 0xffffffffu'), 3)
        self.assertIn('[[early_fragment_tests]] fragment main0_out main0(', out)

    def _ubo_src(self, body, extra_helpers=''):
        return ('''#include <metal_stdlib>
using namespace metal;
struct C4 { float4 _m0[16]; };
struct spvDescriptorSetBuffer0
{
    constant C4* fp_c4 [[id(0)]];
    array<texture2d<float>, 1048576> fp_t2d_cb0_40000000 [[id(1)]];
};
struct VOut { float4 p [[position]]; float2 uv [[user(locn0)]]; };
struct main0_out { float4 c [[color(0)]]; };
''' + extra_helpers + '''
fragment main0_out main0(VOut in [[stage_in]], constant spvDescriptorSetBuffer0& spvDescriptorSet0 [[buffer(0)]])
{
    constexpr sampler s(filter::nearest);
    main0_out out = {};
''' + body + '''
    return out;
}
''')

    def test_dedup_float4_ubo_and_packed_wide_load(self):
        body = '''    float4 _10 = (*spvDescriptorSet0.fp_c4)._m0[12];
    uint _12 = as_type<uint>(_10.x) & 1048575u;
    uint _14 = as_type<uint>((*spvDescriptorSet0.fp_c4)._m0[12].x) & 1048575u;
    packed_uint4 _dmw0 = *(constant packed_uint4*)&(*spvDescriptorSet0.fp_c4)._m0[4];
    float _20 = as_type<float>(_dmw0.y);
    uint _22 = as_type<uint>(_20) & 1048575u;
    uint _24 = as_type<uint>(_dmw0.y) & 1048575u;
    out.c = spvDescriptorSet0.fp_t2d_cb0_40000000[_12].sample(s, in.uv)
          + spvDescriptorSet0.fp_t2d_cb0_40000000[_14].sample(s, in.uv + 0.1)
          + spvDescriptorSet0.fp_t2d_cb0_40000000[_22].sample(s, in.uv + 0.2)
          + spvDescriptorSet0.fp_t2d_cb0_40000000[_24].sample(s, in.uv + 0.3);
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body))
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        self.assertIn('uint dm_pm_1 = 0xffffffffu;', out)
        self.assertNotIn('dm_pm_2', out)
        self.assertEqual(out.count('dm_pm_0 == 0xffffffffu'), 2)
        self.assertEqual(out.count('dm_pm_1 == 0xffffffffu'), 2)

    def test_dedup_pre_loop_invariant_hoisted_and_loop_varying_not_cached(self):
        # Pre-loop float handle read inside a loop MUST hoist to function top; loop-varying counter MUST NOT cache
        body = '''    float _10 = (*spvDescriptorSet0.fp_c4)._m0[2].x;
    float4 acc = float4(0.0);
    for (int i = 0; i < 4; i++)
    {
        uint _20 = as_type<uint>(_10) & 1048575u;
        acc += spvDescriptorSet0.fp_t2d_cb0_40000000[_20].sample(s, in.uv + float(i));
        acc += spvDescriptorSet0.fp_t2d_cb0_40000000[uint(i)].sample(s, in.uv);
    }
    out.c = acc;
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body))
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        self.assertNotIn('dm_pm_1', out)
        # Declaration must appear BEFORE the for loop (hoisted to function top)
        self.assertLess(out.index('uint dm_pm_0 = 0xffffffffu;'), out.index('for (int i = 0;'))
        # Loop-varying uint(i) call must NOT be wrapped in dm_pm_
        self.assertIn('dm_pool_mark(spvDescriptorSet0.fp_t2d_cb0_40000000, min(uint(uint(i)),', out)
        self.assertNotIn('dm_pm_0 = dm_pool_mark(spvDescriptorSet0.fp_t2d_cb0_40000000, min(uint(uint(i)),', out)

    def test_dedup_per_iteration_loop_handle_scoped_inside_loop(self):
        # Handle loaded from UBO indexed by loop counter varies per iteration, but is reused across taps within each iteration:
        # dm_pm_0 MUST be declared INSIDE the loop body (fresh every iteration), NEVER hoisted to function top!
        body = '''    float4 acc = float4(0.0);
    int _lc = 0;
    do
    {
        int _cur = _lc;
        int _off = _cur << 1;
        packed_uint4 _dmw0 = *(constant packed_uint4*)&(*spvDescriptorSet0.fp_c4)._m0[_off];
        float _h = as_type<float>(_dmw0.x);
        uint _a = as_type<uint>(_h) & 1048575u;
        uint _b = as_type<uint>(_h) & 1048575u;
        acc += spvDescriptorSet0.fp_t2d_cb0_40000000[_a].sample(s, in.uv);
        acc += spvDescriptorSet0.fp_t2d_cb0_40000000[_b].sample(s, in.uv + 0.1);
        _lc = _cur + 1;
    } while (_lc < 4);
    out.c = acc;
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body))
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        self.assertEqual(out.count('dm_pm_0 == 0xffffffffu'), 2)
        # MUST be inside do { ... }, strictly AFTER `do\n    {`
        self.assertGreater(out.index('uint dm_pm_0 = 0xffffffffu;'), out.index('do\n    {'))
        self.assertLess(out.index('uint dm_pm_0 = 0xffffffffu;'), out.index('_lc = _cur + 1;'))

    def test_dedup_untaken_branch_keeps_in_scope_idx(self):
        body = '''    float4 _10 = (*spvDescriptorSet0.fp_c4)._m0[1];
    float4 acc = float4(0.0);
    if (in.p.x > 0.5)
    {
        uint _20 = as_type<uint>(_10.x) & 1048575u;
        acc = spvDescriptorSet0.fp_t2d_cb0_40000000[_20].sample(s, in.uv);
    }
    else
    {
        uint _30 = as_type<uint>(_10.x) & 1048575u;
        acc = spvDescriptorSet0.fp_t2d_cb0_40000000[_30].sample(s, in.uv);
    }
    out.c = acc;
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body))
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        # Each branch keeps its own in-scope temporary (_20 in if, _30 in else)
        self.assertIn('dm_pm_0 = dm_pool_mark(spvDescriptorSet0.fp_t2d_cb0_40000000, min(uint(_20),', out)
        self.assertIn('dm_pm_0 = dm_pool_mark(spvDescriptorSet0.fp_t2d_cb0_40000000, min(uint(_30),', out)

    def test_dedup_thread_ref_helper_scoped_per_arg(self):
        helper = 'static inline void mutate_arg(thread const int& ro, thread uint& rw) { rw = uint(ro) + 1u; }\n'
        body = '''    uint _10 = as_type<uint>((*spvDescriptorSet0.fp_c4)._m0[0].x) & 1048575u;
    uint _11 = as_type<uint>((*spvDescriptorSet0.fp_c4)._m0[0].x) & 1048575u;
    uint _mut = as_type<uint>((*spvDescriptorSet0.fp_c4)._m0[1].x) & 1048575u;
    int _ro = 3;
    float4 c = spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv)
             + spvDescriptorSet0.fp_t2d_cb0_40000000[_11].sample(s, in.uv)
             + spvDescriptorSet0.fp_t2d_cb0_40000000[_mut].sample(s, in.uv);
    mutate_arg(_ro, _mut);
    c += spvDescriptorSet0.fp_t2d_cb0_40000000[_mut].sample(s, in.uv);
    out.c = c;
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body, helper))
        # _10/_11 ARE cached despite unrelated helper having thread uint&
        self.assertIn('uint dm_pm_0 = 0xffffffffu;', out)
        self.assertEqual(out.count('dm_pm_0 == 0xffffffffu'), 2)
        # _mut (passed to mutable thread uint& rw) MUST NOT be cached
        self.assertNotIn('dm_pm_1', out)
        self.assertNotIn('dm_pm_0 = dm_pool_mark(spvDescriptorSet0.fp_t2d_cb0_40000000, min(uint(_mut),', out)

    def test_dedup_reassigned_and_shadowed_never_cached(self):
        body = '''    uint _10 = 1u;
    float4 c = spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv);
    _10 = 2u;
    c += spvDescriptorSet0.fp_t2d_cb0_40000000[_10].sample(s, in.uv);
    { uint _20 = 3u; c += spvDescriptorSet0.fp_t2d_cb0_40000000[_20].sample(s, in.uv); }
    { uint _20 = 4u; c += spvDescriptorSet0.fp_t2d_cb0_40000000[_20].sample(s, in.uv); }
    out.c = c;
'''
        out = dmsh_reflect.pool_arrays(self._ubo_src(body))
        self.assertNotIn('dm_pm_', out)


RUNNER = r'''#import <Metal/Metal.h>
#include "t_mtl4.h"
// argv: source, mode (0 back to front, 1 front to back), variant (u undefined, f false, t true), repeats. Prints "ms <best GPU ms>", "seen <bitmap word 0>", "sum <pixels>"
int main(int argc, char **argv) { @autoreleasepool {
  if (argc < 5) return 3;
  id<MTLDevice> d = t4_dev(); NSError *e = nil;
  NSString *src = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&e];
  id<MTLLibrary> lib = src ? t4_lib(src, nil, &e) : nil;
  if (!lib) { fprintf(stderr, "library: %s\n", e.description.UTF8String); return 1; }
  MTLFunctionConstantValues *cv = nil;
  if (argv[3][0] != 'u') { cv = [MTLFunctionConstantValues new]; BOOL v = argv[3][0] == 't'; [cv setConstantValue:&v type:MTLDataTypeBool atIndex:218]; }
  id<MTLFunction> fs = [lib newFunctionWithName:@"main0"].functionConstantsDictionary.count ? t4_fn_cv(lib, @"main0", cv, &e) : t4_fn(lib, @"main0");
  MTLRenderPipelineDescriptor *rd = [MTLRenderPipelineDescriptor new];
  rd.vertexFunction = t4_fn(lib, @"vs"); rd.fragmentFunction = fs; rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
  id<MTLRenderPipelineState> ps = t4_rps(rd, &e);
  if (!ps) { fprintf(stderr, "pipeline: %s\n", e.description.UTF8String); return 1; }
  MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new]; dd.depthCompareFunction = MTLCompareFunctionLess; dd.depthWriteEnabled = YES;
  id<MTLDepthStencilState> ds = [d newDepthStencilStateWithDescriptor:dd];
  MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:SIZE height:SIZE mipmapped:NO];
  cd.usage = MTLTextureUsageRenderTarget; cd.storageMode = MTLStorageModeShared;
  id<MTLTexture> color = [d newTextureWithDescriptor:cd];
  MTLTextureDescriptor *zd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:SIZE height:SIZE mipmapped:NO];
  zd.usage = MTLTextureUsageRenderTarget; zd.storageMode = MTLStorageModePrivate;
  id<MTLTexture> depth = [d newTextureWithDescriptor:zd];
  // the pool: struct spvPool_ { uint n; ulong seen; array<texture2d<float>, 1> e; }, IDs 0-3, each a 4x4 texture of its own colours
  id<MTLBuffer> seen = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared], pool = [d newBufferWithLength:16 + 8 * 4 options:MTLResourceStorageModeShared];
  id<MTLBuffer> args = [d newBufferWithLength:16 options:MTLResourceStorageModeShared];
  NSMutableArray *texs = [NSMutableArray array];
  for (int i = 0; i < 4; i++) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    td.storageMode = MTLStorageModeShared; id<MTLTexture> t = [d newTextureWithDescriptor:td];
    uint32_t px[16]; for (int k = 0; k < 16; k++) px[k] = 0xff000000u | (uint32_t)(i * 60 + k * 9) << 8 | (uint32_t)(k * 13 + i);
    [t replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:px bytesPerRow:16];
    [texs addObject:t];
    ((MTLResourceID *)((uint8_t *)pool.contents + 16))[i] = t.gpuResourceID;
  }
  *(uint32_t *)pool.contents = 3; *(uint64_t *)((uint8_t *)pool.contents + 8) = seen.gpuAddress; *(uint64_t *)args.contents = pool.gpuAddress;
  unsigned lf[2] = {LAYERS, (unsigned)atoi(argv[2])};
  double best = 1e9; int reps = atoi(argv[4]);
  for (int r = 0; r < reps; r++) {
    memset(seen.contents, 0, 4096);
    T4 *cb = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1.0; rp.depthAttachment.storeAction = MTLStoreActionDontCare;
    id<MTL4RenderCommandEncoder> en = t4_pass(cb, rp);
    [en setRenderPipelineState:t4_keep(cb, ps)]; [en setDepthStencilState:t4_keep(cb, ds)];
    t4_buf(cb, en, T4_FS, args, 0, 0); t4_bytes(cb, en, T4_VS, lf, sizeof lf, 1);
    t4_use(cb, pool); t4_use(cb, seen); for (id t in texs) t4_use(cb, t);
    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3 instanceCount:LAYERS];
    t4_end(cb, en);
    [cb->cb endCommandBuffer];
    MTL4CommitOptions *opt = [MTL4CommitOptions new]; dispatch_semaphore_t sem = dispatch_semaphore_create(0); __block double ms = -1; __block int bad = 0;
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) { bad = f.error != nil; ms = (f.GPUEndTime - f.GPUStartTime) * 1e3; t4_release(cb); dispatch_semaphore_signal(sem); }];
    os_unfair_lock_lock(&g_t4_lk); [g_t4_res commit]; os_unfair_lock_unlock(&g_t4_lk);
    id<MTL4CommandBuffer> cbs[] = {cb->cb}; [g_t4_q commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (bad) { fprintf(stderr, "GPU error\n"); return 1; }
    if (ms < best) best = ms;
  }
  uint64_t sum = 0; const uint8_t *p = color.buffer ? NULL : NULL; (void)p;
  uint8_t *px = malloc(SIZE * SIZE * 4); [color getBytes:px bytesPerRow:SIZE * 4 fromRegion:MTLRegionMake2D(0, 0, SIZE, SIZE) mipmapLevel:0];
  for (size_t i = 0; i < SIZE * SIZE * 4; i++) sum = sum * 1099511628211ull + px[i];
  printf("ms %.4f\nseen %u\nsum %llu\n", best, *(uint32_t *)seen.contents, (unsigned long long)sum);
  return 0;
} }
'''.replace('LAYERS', str(LAYERS)).replace('SIZE', str(SIZE))


@unittest.skipUnless(os.environ.get('DMSH_TEST_GPU') and sys.platform == 'darwin' and shutil.which('xcrun'), 'set DMSH_TEST_GPU=1 on a Mac with Xcode')
class OnGpu(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='pool_mark_'); cls.work = Path(cls.tmp.name)
        (cls.work / 'run.m').write_text(RUNNER)
        subprocess.run(['clang', '-fobjc-arc', '-O1', '-I', str(Path(__file__).resolve().parent), str(cls.work / 'run.m'), '-framework', 'Metal', '-framework', 'Foundation',
                        '-o', str(cls.work / 'run')], check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls): cls.tmp.cleanup()

    def run_one(self, src, mode, variant, reps=7):
        name = self.work / f's{abs(hash(src))}.metal'; name.write_text(src)
        r = subprocess.run([str(self.work / 'run'), str(name), str(mode), variant, str(reps)], capture_output=True, text=True, timeout=300)
        if r.returncode == 2: self.skipTest('no Metal 4 device')
        self.assertEqual(r.returncode, 0, r.stderr)
        v = dict(line.split(' ', 1) for line in r.stdout.split('\n') if line)
        return float(v['ms']), int(v['seen']), int(v['sum'])

    def check(self, discard, mode, what):
        src = shader(discard)
        und, fal, tru = (self.run_one(src, mode, v) for v in 'uft')
        none = self.run_one(shader(discard, pool=False).replace('READ', ''), mode, 'u')
        print(f'\n{what}: GPU ms with the marks (undefined) {und[0]:.3f}, false {fal[0]:.3f}, compiled out {tru[0]:.3f}; no pool read {none[0]:.3f}', file=sys.stderr)
        self.assertEqual(und[2], tru[2], 'the same pixels with the marks and without')
        self.assertEqual(und[2], fal[2])
        self.assertEqual((und[1], fal[1]), (0xf, 0xf), 'IDs 0-3 marked when the marks run')
        self.assertEqual(tru[1], 0, 'no mark compiled out')
        return und[0], fal[0], tru[0], none[0]

    def test_hidden_surface_removal(self):   # opaque, back to front, [[early_fragment_tests]]: only hidden surface removal keeps the far layers from being shaded
        on, fal, off, none = self.check(False, 0, 'opaque layers back to front')
        self.assertLess(off, on * 0.5, 'without the marks hidden surface removal shades the nearest layer only')
        self.assertGreater(fal, on * 0.6, 'false keeps the marks (negative control)')
        self.assertLess(off, none * 2.0 + 0.05, 'without the marks about as fast as no pool read')

    def test_early_depth_test_with_discard(self):   # a discarding shader front to back: its depth test is late while the mark's store is in it
        on, fal, off, none = self.check(True, 1, 'discarding layers front to back')
        self.assertLess(off, on * 0.5, 'without the marks the far layers fail an early depth test')
        self.assertGreater(fal, on * 0.6)


if __name__ == '__main__':
    unittest.main()
