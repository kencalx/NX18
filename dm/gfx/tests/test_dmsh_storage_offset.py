#!/usr/bin/env python3
"""Storage buffer bases through the offline translator (GlobalToStorage.cs). A word of the shader's own embedded c[1] is a literal, never a buffer's address: an address built
from one reaches the raw pool lookup (cb_slot 0xff), as upstream NXNative fb7c1a308 does for Hogwarts Legacy (CanHoldBaseAddress). NX 18 takes this test alone from upstream's file:
its other two (a uniform word << 4 stays a storage access's offset, upstream 713ac08eb) wait on that port. test_dmsh_cube_compare_gradient.py uses translate() too, and
test_dmsh_compute_uniform_handles.py and test_dmsh_raw_pointers.py its encoders, as upstream's do. Needs DMSH_TEST_XLATE (the translator) like the other translator tests."""
import json, os, struct, subprocess, sys, tempfile, unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_dmsh_maxwell_ftz import EXIT, PT, RZ, TOOLS, code, sts   # noqa: E402
sys.path.insert(0, str(TOOLS))
import dmsh_chain, dmsh_geometry   # noqa: E402  (the chain's MSL version)


def mov_c(rd, slot, offset): return 0x4c98 << 48 | 0xf << 39 | slot << 34 | offset // 4 << 20 | PT << 16 | rd                                 # MOV rd, c[slot][offset]
def shl_i(rd, a, n): return 0x3848 << 48 | n << 20 | PT << 16 | a << 8 | rd                                                                 # SHL rd, a, n
def iadd_c(rd, a, slot, offset, cc=False, x=False): return 0x4c10 << 48 | cc << 47 | x << 43 | slot << 34 | offset // 4 << 20 | PT << 16 | a << 8 | rd   # IADD[.CC][.X] rd, a, c[slot][offset]
def ldg(rd, a): return 0xeed0 << 48 | 4 << 48 | 1 << 45 | PT << 16 | a << 8 | rd                                                            # LDG.E.32 rd, [a]
def local_word(op, reg, offset): return op << 48 | offset << 20 | PT << 16 | RZ << 8 | reg                                                  # LDL.B32 / STL.B32


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class StorageOffset(unittest.TestCase):
    def translate(self, job, code_bytes):   # the translator's report and the shader's Metal source
        with tempfile.TemporaryDirectory(prefix='storage_offset_') as d:
            work = Path(d); (work / 'k.bin').write_bytes(code_bytes)
            (work / 'jobs.json').write_text(json.dumps([dict(key='k', code=str(work / 'k.bin'), tex={}, img={}, attr={}, fout={}, local=[32, 1, 1], debug=True, **job)]))
            r = subprocess.run([os.environ['DMSH_TEST_XLATE'], str(work / 'jobs.json'), d], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            res = json.loads((work / 'k.res.json').read_text())
            dmsh_geometry.flatten_sets(work / 'k.spv')
            r = subprocess.run([str(TOOLS / 'spirv_cross_bin/spirv-cross'), *dmsh_chain.CROSS_MSL, str(work / 'k.spv')], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            return res, r.stdout

    def test_embedded_constants_are_not_storage_buffer_bases(self):
        c1 = bytes(0x48) + struct.pack('<2f', 1.0, 2.0)
        body = code(mov_c(1, 3, 4), shl_i(1, 1, 4), iadd_c(2, 1, 1, 0x48),
                    local_word(0xef54, 2, 40), local_word(0xef44, 6, 40), mov_c(7, 3, 8),
                    ldg(4, 6), sts(4, 8), EXIT)
        res, _ = self.translate(dict(stage='cs', c1=c1.hex(), shared=0x1000), body)
        self.assertEqual([s['cb_slot'] for s in res['sbufs']], [0xff], res['sbufs'])


if __name__ == '__main__':
    unittest.main()
