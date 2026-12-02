#!/usr/bin/env python3
"""dmsh_rewrite.py float_add_msl: a float add to storage memory (RED.F32's compare-and-swap loop, InstEmitMemory EmitAtomicAddF32) as one native atomic_fetch_add on a device
atomic_float, called through a noinline leaf helper (dm_atomic_add_f32) so Apple's AGX3 back end does not hoist the float atomic into the constant program, where
GlobalISel cannot select it (upstream 73150dd93). The loop as spirv-cross writes it is replaced and any other loop is left alone; a later read of its retry flag still gets false. On this Mac's GPU 8,192 threads
adding into the same four words, through the loop and through the rewrite, reach the exact sums. test_dmsh_ampere_alu.py FloatRed checks that the translator's own loop is the one rewritten (PR #1930)."""
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain
import dmsh_rewrite
float_add_msl = dmsh_rewrite.float_add_msl
HEAD = 'using namespace metal;\n'
HELPER = dmsh_rewrite.FLOAT_ADD_HELPER


def mac_metal():   # dmsh_build.py's MAC_METAL, read without running the script
    import ast
    for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body:
        if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'MAC_METAL' for t in n.targets):
            return eval(compile(ast.Expression(n.value), 'dmsh_build.py', 'eval'), {'dmsh_chain': dmsh_chain})
    raise AssertionError('no MAC_METAL in dmsh_build.py')

# The loop of 6e28359aa3558f61 (Ocarina of Time), on word w of buffer b, adding v
def loop(b, w, v, n):
    return f"""    bool _{n};
    do
    {{
        float _{n + 1} = as_type<float>({b}._m0[{w}]);
        float _{n + 2} = _{n + 1} + {v};
        uint _{n + 3} = as_type<uint>(_{n + 1});
        uint _{n + 4};
        do
        {{
            _{n + 4} = _{n + 3};
        }} while (!atomic_compare_exchange_weak_explicit((device atomic_uint*)&{b}._m0[{w}], &_{n + 4}, as_type<uint>(_{n + 2}), memory_order_relaxed, memory_order_relaxed) && _{n + 4} == _{n + 3});
        uint _{n + 5} = _{n + 4};
        _{n} = int(_{n + 5}) != as_type<int>(_{n + 1});
    }} while (_{n});
"""

KERNEL = """#include <metal_stdlib>
using namespace metal;
struct B { uint _m0[1]; };
kernel void k(device B& b [[buffer(0)]], uint id [[thread_position_in_grid]])
{
    float v = float(id & 7u) * 0.25f, w = 1.0f;
%s}
"""


class FloatAdd(unittest.TestCase):
    def test_loop_becomes_one_atomic_add(self):
        src = HEAD + loop('(*spvDescriptorSet0.cp_s4)', 0, '_2580', 10) + loop('(*spvDescriptorSet0.cp_s4)', 'int(_7)', '_2572', 20)
        out = float_add_msl(src)
        self.assertEqual(out, HEAD + HELPER
                              + '    dm_atomic_add_f32((device atomic_float*)&(*spvDescriptorSet0.cp_s4)._m0[0], _2580);\n'
                              + '    bool _10 = false;\n'
                              + '    dm_atomic_add_f32((device atomic_float*)&(*spvDescriptorSet0.cp_s4)._m0[int(_7)], _2572);\n'
                              + '    bool _20 = false;\n')
        self.assertEqual(float_add_msl(out), out)   # idempotent

    def test_exact_add_too(self):   # the translator's exact form (XLATE_REDUCED=0): spvFAdd(old, v)
        src = HEAD + loop('b', 0, 'v', 10).replace('_11 + v;', 'spvFAdd(_11, v);')
        self.assertEqual(float_add_msl(src), HEAD + HELPER
                                           + '    dm_atomic_add_f32((device atomic_float*)&b._m0[0], v);\n'
                                           + '    bool _10 = false;\n')

    def test_missing_using_namespace_raises(self):
        with self.assertRaises(ValueError):
            float_add_msl(loop('b', 0, 'v', 10))

    def test_live_retry_flag_is_false_after_add(self):
        tail = '    b._m0[0] = uint(_10);\n'
        for add in ('_11 + v', 'spvFAdd(_11, v)'):
            with self.subTest(add=add):
                src = HEAD + loop('b', 0, 'v', 10).replace('_11 + v', add) + tail
                out = float_add_msl(src)
                self.assertNotIn('atomic_compare_exchange_weak_explicit', out)
                self.assertIn('    bool _10 = false;\n', out)   # the do-while can only finish with this value
                self.assertTrue(out.endswith(tail))

    def test_other_words_and_shapes_left_alone(self):
        other = loop('b', 0, 'v', 10).replace('&b._m0[0], &', '&b._m0[1], &')   # the swap on another word than the read
        self.assertEqual(float_add_msl(other), other)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_sums_on_gpu(self):
        body = loop('b', 0, 'v', 10) + loop('b', 1, 'w', 20) + loop('b', 2, 'v', 30) + loop('b', 3, 'w', 40)
        body += '    if (_10 || _20 || _30 || _40) { b._m0[0] = as_type<uint>(-1.0f); }\n'
        runner = r'''#include "t_mtl4.h"
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = t4_dev(); NSError *e = nil;
    for (int k = 1; k < ac; k++) {
        id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[k])] error:&e]; if (!l) { puts(e.description.UTF8String); return 1; }
        id<MTLComputePipelineState> ps = t4_cps(t4_fn(l, @"k"), &e); if (!ps) { puts(e.description.UTF8String); return 1; }
        id<MTLBuffer> b = [d newBufferWithLength:16 options:MTLResourceStorageModeShared]; memset(b.contents, 0, 16);
        T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
        [ce setComputePipelineState:t4_keep(c, ps)]; t4_buf(c, ce, T4_CS, b, 0, 0); [ce dispatchThreads:MTLSizeMake(8192, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)]; t4_end(c, ce);
        if (t4_wait(c) != MTLCommandBufferStatusCompleted) return 1;   // status 2 is only t4_dev's: no Metal 4 device
        const float *f = b.contents; printf("%g %g %g %g\n", f[0], f[1], f[2], f[3]);
    }
    return 0;
} }
'''
        with tempfile.TemporaryDirectory() as w:
            w = Path(w); libs = []
            for name, src in (('loop', KERNEL % body), ('native', float_add_msl(KERNEL % body))):
                (w / f'{name}.metal').write_text(src)
                subprocess.run([*mac_metal(), str(w / f'{name}.metal'), '-o', str(w / f'{name}.air')], check=True, capture_output=True)   # the chain's flags: its deployment target is its language version
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / f'{name}.air'), '-o', str(w / f'{name}.metallib')], check=True)
                libs.append(str(w / f'{name}.metallib'))
            self.assertIn('atomic_float', (w / 'native.metal').read_text())
            self.assertIn('dm_atomic_add_f32', (w / 'native.metal').read_text())
            (w / 'r.m').write_text(runner)
            subprocess.run(['clang', '-fobjc-arc', '-I', str(Path(__file__).resolve().parent), '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)   # -I: t_mtl4.h, the Metal 4 command buffers the runner uses (NX 18 has no classic queue)
            out = subprocess.run([str(w / 'r')] + libs, capture_output=True, text=True)
            if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
            want = f'{sum((i & 7) * 0.25 for i in range(8192)):g} 8192 {sum((i & 7) * 0.25 for i in range(8192)):g} 8192'
            self.assertEqual(out.stdout.split('\n')[:2], [want, want], out.stdout + out.stderr)


    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_compiles_for_iphone(self):   # atomic_float at the iPhone libraries' deployment target and flags (ios_metal.METAL)
        sys.path.insert(0, str(TOOLS.parents[1] / 'ios/tools')); import ios_metal
        with tempfile.TemporaryDirectory() as w:
            body = loop('b', 0, 'v', 10) + '    if (_10) { b._m0[0] = 0u; }\n'
            src = Path(w) / 'n.metal'; src.write_text(float_add_msl(KERNEL % body))
            r = subprocess.run([*ios_metal.METAL, str(src), '-o', str(Path(w) / 'n.air')], capture_output=True, text=True)
            if 'SDK "iphoneos" cannot be located' in r.stderr: self.skipTest('no iPhone SDK')
            self.assertEqual(r.returncode, 0, r.stderr)

if __name__ == '__main__':
    unittest.main()
