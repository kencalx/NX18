#!/usr/bin/env python3
"""Maxwell instruction fields the emitters ignored, found by checking every built Switch 1 game's instruction words against NVIDIA's nvdisasm (SM53).

Each case is a synthetic compute shader: per lane, R1..R7 come from shared memory [lane * 32 + 0..24], the instructions under test run, and their results go
back to the lane's first words. The GPU cases run the translator's output (spirv-cross with the chain's arguments, the Mac's Metal flags) on this Mac's GPU, 32 lanes
per threadgroup, and compare every lane with the reading of NVIDIA's disassembler and ISA. The translator cases check the MSL alone, and run without a GPU.
Needs DMSH_TEST_XLATE (the translator); the GPU cases also DMSH_TEST_GPU=1 on a Mac with Xcode, as test_dmsh_shfl.py."""
import array
import ast
import json
import os
from pathlib import Path
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_dmsh_maxwell_ftz import EXIT, RZ, code, s2r_tid

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain
import dmsh_geometry
MAC_METAL = next(ast.literal_eval(n.value) for n in ast.parse((TOOLS / 'dmsh_build.py').read_text()).body   # the Mac compile, read without running dmsh_build.py
                 if isinstance(n, ast.Assign) and getattr(n.targets[0], 'id', None) == 'MAC_METAL')
LANES, WORDS = 32, 8   # per threadgroup; per lane, in and out (R1..R7 read the first seven)
GPU = bool(os.environ.get('DMSH_TEST_GPU')) and sys.platform == 'darwin' and bool(shutil.which('xcrun'))


def lds(rd, offset): return 0xef4c000000070000 | rd | 8 << 8 | offset << 20    # LDS R<rd>, [R8 + offset]
def sts(rd, offset): return 0xef5c000000070000 | rd | 8 << 8 | offset << 20    # STS [R8 + offset], R<rd>
def mov_r(rd, ra, mask): return 0x5c98000000070000 | mask << 39 | ra << 20 | rd   # MOV Rd, Ra, mask (quad lanes it writes, bits 39..42)
def f2f_h_f(rd, rb, rnd=3): return 0x5ca8000000070900 | rnd << 39 | rb << 20 | rd    # F2F.F16.F32 Rd, Rb; rounding 3 = .RZ, 0 = round to nearest


def iadd3_r(rd, a, b, c, neg=(0, 0, 0), x=False, cc=False):   # IADD3[.X] Rd[.CC], [-]a, [-]b, [-]c (register form: CC 47, X 48, negations 51 / 50 / 49)
    return 0x5cc0000000070000 | rd | a << 8 | b << 20 | c << 39 | int(cc) << 47 | int(x) << 48 | neg[2] << 49 | neg[1] << 50 | neg[0] << 51


def iadd_r(rd, a, b, neg=0, x=False, cc=False):   # IADD[.X] Rd[.CC], a, b; neg 1 = -b, 2 = -a (bits 48..49; CC 47, X 43)
    return 0x5c10000000070000 | rd | a << 8 | b << 20 | neg << 48 | int(cc) << 47 | int(x) << 43
def isetp_x(cmp, a, b): return 0x5b60000000070007 | a << 8 | b << 20 | 7 << 39 | 1 << 43 | cmp << 49   # ISETP.<cmp>.U32.X.AND P0, PT, a, b, PT
def mov32i(rd, value): return 0x010000000007f000 | rd | (value & 0xffffffff) << 20
def sel_p0(rd, a, b): return 0x5ca0000000070000 | rd | a << 8 | b << 20   # SEL Rd, a, b, P0


def i2f_f_i(rd, rb, signed, rnd=3, neg=False):   # I2F.F32.U32 / .S32 Rd, [-]Rb; rounding 3 = .RZ, 0 = round to nearest (bits 39..40; signed 13, negate 45)
    return 0x5cb8000000070a00 | rnd << 39 | int(signed) << 13 | int(neg) << 45 | rb << 20 | rd


def f32_rz(n):
    """an integer to F32 bits toward zero"""
    m = abs(n)
    m &= ~((1 << max(m.bit_length() - 24, 0)) - 1)
    return struct.unpack('<I', struct.pack('<f', float(-m if n < 0 else m)))[0]


def f32(bits): return struct.unpack('<f', struct.pack('<I', bits))[0]
def half_value(h): return struct.unpack('<e', struct.pack('<H', h))[0]
HALVES = [half_value(h) for h in range(0x7c00)]   # every finite half from +0 up, in order


def half_rz(bits):
    """F32 bits to F16 bits toward zero (NaN: any NaN; a finite value never rounds up to infinity)"""
    sign = bits >> 16 & 0x8000
    if bits & 0x7fffffff > 0x7f800000: return None
    if bits & 0x7fffffff == 0x7f800000: return sign | 0x7c00
    x = abs(f32(bits))
    lo, hi = 0, len(HALVES) - 1   # the largest half not above x
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if HALVES[mid] <= x: lo = mid
        else: hi = mid - 1
    return sign | lo


def f2f_inputs():
    rng = random.Random(53)
    v = [0, 0x80000000, 0x7f800000, 0xff800000, 0x7fc00000, 0x3f800000, 0x3f7fffff, 0xbf7fffff, 0x477fe000, 0x477fefff, 0x477ff000, 0x477fffff, 0x7f7fffff,
         0x33800000, 0x337fffff, 0x33000001, 0x00000001, 0x80000001, 0x387fe000, 0x387ff000, 0x387fffff]
    for h in rng.sample(range(1, 0x7c00), 600):   # each side of a half, and its midpoints with the next one
        b = struct.unpack('<I', struct.pack('<f', HALVES[h]))[0]
        v += [b, b + 1, b - 1, b | 0x80000000, (b + 1) | 0x80000000]
        if h + 1 < 0x7c00:
            m = struct.unpack('<I', struct.pack('<f', (HALVES[h] + HALVES[h + 1]) / 2))[0]
            v += [m - 1, m, m + 1, m | 0x80000000]
    v += [rng.getrandbits(1) << 31 | rng.randrange(0x30000000, 0x48000000) for _ in range(2000)]
    return v


def program(body, outs):
    """R8 = lane * 32; R1..R7 = the lane's first seven words; body; outs[i] stored to word i"""
    pre = [s2r_tid(9), 0x3848000000070008 | 9 << 8 | 5 << 20] + [lds(1 + i, 4 * i) for i in range(7)]   # SHL R8, R9, 5
    return code(*pre, *body, *[sts(r, 4 * i) for i, r in enumerate(outs)], EXIT)


def translate(work, instructions):
    (work / 'k.bin').write_bytes(instructions)
    (work / 'k.spv').unlink(missing_ok=True)
    (work / 'jobs.json').write_text(json.dumps([dict(key='k', stage='cs', arch='sm50', code=str(work / 'k.bin'), tex={}, img={}, attr={}, fout={},
                                                     local=[LANES, 1, 1], debug=True, reduced=True, shared=LANES * WORDS * 4)]))
    r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), str(work)], capture_output=True, text=True)
    if r.returncode or not (work / 'k.spv').exists(): raise AssertionError(r.stdout + r.stderr)
    dmsh_geometry.flatten_sets(work / 'k.spv')
    r = subprocess.run([dmsh_chain.SPIRV_CROSS, *dmsh_chain.CROSS_MSL, str(work / 'k.spv')], capture_output=True, text=True)
    if r.returncode: raise AssertionError(r.stderr)
    return r.stdout


def harness(msl):
    """Seed each lane's shared words from buffer 30 and copy them back at every return."""
    start = msl.index('kernel void main0(') + len('kernel void main0(')
    msl = msl[:start] + 'device uint* dm_io [[buffer(30)]], uint dm_lane [[thread_index_in_threadgroup]], uint3 dm_group [[threadgroup_position_in_grid]], ' + msl[start:]
    start = msl.index('{', msl.index('kernel void main0(')) + 1
    end = msl.rindex('}')
    body = msl[start:end]
    shared = re.search(r'threadgroup (?:spvUnsafeArray<uint, \d+> (\w+)|uint (\w+)\[\d+\]);', body)
    if not shared: raise ValueError('no shared array')
    name = shared.group(1) or shared.group(2)
    n = LANES * WORDS
    seed = (f'\n    for (uint dm_i = 0; dm_i < {WORDS}; dm_i++) {name}[dm_lane * {WORDS} + dm_i] = dm_io[dm_group.x * {n} + dm_lane * {WORDS} + dm_i];'
            '\n    threadgroup_barrier(mem_flags::mem_threadgroup);\n')
    dump = f'for (uint dm_i = 0; dm_i < {WORDS}; dm_i++) dm_io[dm_group.x * {n} + dm_lane * {WORDS} + dm_i] = {name}[dm_lane * {WORDS} + dm_i];'
    body = body[:shared.end()] + seed + body[shared.end():]
    return msl[:start] + re.sub(r'\breturn;', '{ ' + dump + ' return; }', body) + '\n    ' + dump + '\n' + msl[end:]


T4_DIR = str(Path(__file__).resolve().parent)   # t_mtl4.h, the Metal 4 command buffers the runner uses
RUNNER = r'''#import <Metal/Metal.h>
#include "t_mtl4.h"
int main(int argc, char **argv) { @autoreleasepool {
  id<MTLDevice> d = t4_dev(); if (!d) return 1;   // t4_dev itself exits 2 without a Metal 4 device
  NSError *e = nil;
  id<MTLLibrary> lib = [d newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&e];
  id<MTLComputePipelineState> ps = t4_cps(t4_fn(lib, @"main0"), &e);
  if (!ps || ps.threadExecutionWidth != 32) { fprintf(stderr, "pipeline: %s\n", e.description.UTF8String); return 1; }
  NSData *in = [NSData dataWithContentsOfFile:@(argv[2])];
  id<MTLBuffer> b = [d newBufferWithBytes:in.bytes length:in.length options:MTLResourceStorageModeShared];
  T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
  [ce setComputePipelineState:t4_keep(cb, ps)]; t4_buf(cb, ce, T4_CS, b, 0, 30);
  [ce dispatchThreadgroups:MTLSizeMake(in.length / (32 * 8 * 4), 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
  t4_end(cb, ce);
  if (t4_wait(cb) != MTLCommandBufferStatusCompleted) return 1;
  return [[NSData dataWithBytes:b.contents length:in.length] writeToFile:@(argv[2]) atomically:YES] ? 0 : 1;
} }
'''


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class MaxwellFields(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix='maxwell_nvdisasm_')
        cls.work = Path(cls.tmp.name)
        cls.runner = None

    @classmethod
    def tearDownClass(cls): cls.tmp.cleanup()

    def msl(self, body, outs): return translate(self.work, program(body, outs))

    def run_gpu(self, body, outs, rows):
        """rows: a list of words per lane (up to 8), any number of lanes; returns each lane's eight words after the shader"""
        if not GPU: self.skipTest('set DMSH_TEST_GPU=1 on a Mac with Xcode')
        work = self.work
        if self.runner is None:
            (work / 'run.m').write_text(RUNNER)
            subprocess.run(['clang', '-fobjc-arc', '-O1', '-I', T4_DIR, str(work / 'run.m'), '-framework', 'Metal', '-framework', 'Foundation', '-o', str(work / 'run')],
                           check=True, capture_output=True)
            probe = subprocess.run([str(work / 'run'), str(work / 'none.metallib'), str(work / 'none.bin')], capture_output=True, text=True, timeout=60)
            if probe.returncode == 2: self.skipTest(probe.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
            type(self).runner = work / 'run'
        (work / 'k.metal').write_text(harness(self.msl(body, outs)))
        subprocess.run([*MAC_METAL, str(work / 'k.metal'), '-o', str(work / 'k.air')], check=True, capture_output=True)
        subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(work / 'k.air'), '-o', str(work / 'k.metallib')], check=True, capture_output=True)
        rows = [list(row) + [0] * (WORDS - len(row)) for row in rows]
        rows += [[0] * WORDS] * (-len(rows) % LANES)
        (work / 'io.bin').write_bytes(array.array('I', [w & 0xffffffff for row in rows for w in row]).tobytes())
        r = subprocess.run([str(self.runner), str(work / 'k.metallib'), str(work / 'io.bin')], capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        out = array.array('I'); out.frombytes((work / 'io.bin').read_bytes())
        return [list(out[i:i + WORDS]) for i in range(0, len(out), WORDS)]

    # MOV Rd, Ra, mask: bits 39..42 are the lanes of each quad it writes (Bayonetta 3, Final Fantasy Resonance); the others keep Rd
    def test_mov_quad_mask_writes_only_its_lanes(self):
        rows = [[0x1000 + lane, 0x2000 + lane, 0, 0] for lane in range(LANES)]
        for mask in range(16):
            with self.subTest(mask=hex(mask)):
                got = self.run_gpu([mov_r(1, 2, mask)], [1], rows)
                for lane in range(LANES):
                    self.assertEqual(got[lane][0], rows[lane][1] if mask >> (lane & 3) & 1 else rows[lane][0], f'lane {lane}')

    # F2F.F16.F32.RZ: NVIDIA converts toward zero (Final Fantasy Resonance, Monster Hunter Rise, Smash, Xenoblade 3); the pack alone rounds to nearest
    def test_f2f_f16_toward_zero(self):
        values = f2f_inputs()
        got = self.run_gpu([f2f_h_f(5, 1)], [5], [[b, 0, 0, 0] for b in values])
        for b, row in zip(values, got):
            want = half_rz(b)
            if want is None: self.assertTrue(row[0] & 0x7c00 == 0x7c00 and row[0] & 0x3ff, f'{b:#010x} -> {row[0]:#x}')
            else: self.assertEqual(row[0], want, f'{b:#010x} ({f32(b)!r})')

    def test_f2f_f16_nearest_is_unchanged(self):
        values = [0x3f7fffff, 0x477ff000, 0x387ff000, 0x3f800001]
        got = self.run_gpu([f2f_h_f(5, 1, rnd=0)], [5], [[b, 0, 0, 0] for b in values])
        self.assertEqual([row[0] for row in got[:len(values)]], [0x3c00, 0x7c00, 0x0400, 0x3c00])

    # IADD3 R1.CC, R1, R4, -R2 then IADD3.X R7, R13, R5, -R3 (Luigi's Mansion 3): a 64-bit a + b - c. A negated word is ~x; without .X each adds 1, with .X the
    # carry in (up to 3 from three words) does; the pair gives the 64-bit sum for every sign
    def test_iadd3_carry_pair_is_a_64_bit_sum(self):
        rng = random.Random(64)
        edge = [0, 1, 0xffffffff, 0x80000000, 0xfffffffe]
        values = [[rng.choice(edge) if rng.random() < 0.4 else rng.getrandbits(32) for _ in range(6)] for _ in range(254)] + [[0] * 6, [0xffffffff] * 6]
        for neg in [(a, b, c) for a in (0, 1) for b in (0, 1) for c in (0, 1)]:
            with self.subTest(neg=neg):
                got = self.run_gpu([iadd3_r(9, 1, 3, 5, neg, cc=True), iadd3_r(10, 2, 4, 6, neg, x=True)], [9, 10], values)
                for v, row in zip(values, got):
                    a, b, c = (v[i] | v[i + 1] << 32 for i in (0, 2, 4))
                    want = sum(-n if s else n for n, s in zip((a, b, c), neg)) % (1 << 64)
                    self.assertEqual(row[0] | row[1] << 32, want, [hex(w) for w in v])

    # IADD R1.CC, R6, -R8 then IADD.X R13, R7, -R9 (the same Luigi's Mansion 3 shader): with .X a negated word is ~x, so the pair is the 64-bit difference
    def test_iadd_x_pair_is_a_64_bit_difference(self):
        rng = random.Random(65)
        edge = [0, 1, 0xffffffff, 0x80000000]
        values = [[rng.choice(edge) if rng.random() < 0.4 else rng.getrandbits(32) for _ in range(4)] for _ in range(254)] + [[0] * 4, [0xffffffff] * 4]
        for neg in (1, 2):
            with self.subTest(neg=('-b', '-a')[neg - 1]):
                got = self.run_gpu([iadd_r(9, 1, 3, neg, cc=True), iadd_r(10, 2, 4, neg, x=True)], [9, 10], values)
                for v, row in zip(values, got):
                    a, b = v[0] | v[1] << 32, v[2] | v[3] << 32
                    self.assertEqual(row[0] | row[1] << 32, (a - b if neg == 1 else b - a) % (1 << 64), [hex(w) for w in v])

    # IADD RZ.CC, -R10, R1 then ISETP.GT.U32.X: a 64-bit compare, whose low words' carry is set when the negated word is 0 (-0 = ~0 + 1 carries)
    def test_iadd_negated_zero_carries_into_a_64_bit_compare(self):
        rng = random.Random(66)
        values = [[rng.choice([0, 1, 5, 0xffffffff]), rng.choice([0, 1, 7]), rng.choice([0, 1, 5, 0xffffffff]), rng.choice([0, 1, 7])] for _ in range(256)]
        for cmp, name, want in ((4, 'GT', lambda a, b: a > b), (6, 'GE', lambda a, b: a >= b), (1, 'LT', lambda a, b: a < b), (3, 'LE', lambda a, b: a <= b)):
            with self.subTest(cmp=name):
                got = self.run_gpu([iadd_r(RZ, 1, 3, 1, cc=True), isetp_x(cmp, 2, 4), mov32i(10, 1), sel_p0(9, 10, RZ)], [9], values)
                for v, row in zip(values, got):
                    self.assertEqual(row[0], int(want(v[0] | v[1] << 32, v[2] | v[3] << 32)), [hex(w) for w in v])

    # I2F.F32.U32.RZ / .S32.RZ: NVIDIA converts toward zero (13 games, most of it the compiler's integer division); the conversion alone rounds to nearest from 2^24 up
    def test_i2f_toward_zero(self):
        rng = random.Random(24)
        values = [0, 1, 0xffffff, 0x1000000, 0x1000001, 0x1000003, 0x7fffffff, 0x80000000, 0x80000001, 0xffffffff, 0xfffffffe, 0xff000001, 0x7fffff80, 0x7fffffc0]
        values += [rng.getrandbits(rng.randrange(1, 33)) for _ in range(1000)] + [rng.getrandbits(32) for _ in range(1000)]
        for signed in (False, True):
            for neg in (False, True):
                with self.subTest(signed=signed, neg=neg):
                    got = self.run_gpu([i2f_f_i(9, 1, signed, neg=neg)], [9], [[v] for v in values])
                    for v, row in zip(values, got):
                        n = -v & 0xffffffff if neg else v   # the 32-bit negation first (-(-2^31) is -2^31)
                        n = n - (1 << 32) if signed and n >> 31 else n
                        self.assertEqual(row[0], f32_rz(n), f'{v:#010x}')

    def test_i2f_nearest_is_unchanged(self):
        got = self.run_gpu([i2f_f_i(9, 1, False, rnd=0)], [9], [[0xffffffff], [0x1000001], [0x1000003]])
        self.assertEqual([row[0] for row in got[:3]], [0x4f800000, 0x4b800000, 0x4b800002])

    def test_mov_quad_mask_reads_the_lane(self):
        self.assertIn('thread_index_in_simdgroup', self.msl([mov_r(1, 2, 0x2)], [1]))
        self.assertNotIn('thread_index_in_simdgroup', self.msl([mov_r(1, 2, 0xf)], [1]))   # every lane: a plain copy, as before
        self.assertNotIn('thread_index_in_simdgroup', self.msl([mov_r(RZ, 2, 0x2)], [1]))


if __name__ == '__main__': unittest.main()
