"""The iPad build's CPU check (dm/ios/tools/cpu_scan.py): it finds the instructions the M3 lacks in code compiled for the A20, none in the same code compiled for
the M3, and reads a Mach-O's sections for the iPhone build's sameness check. Small objects compiled here; no app, game or device needed."""
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/ios/tools'))
import cpu_scan  # noqa: E402

# what a C compiler turns into CSSC on the A20 (smax, umin, cnt, ctz, abs on general registers), and plain code
SOURCE = r'''
long imax(long a, long b) { return a > b ? a : b; }
unsigned umin32(unsigned a, unsigned b) { return a < b ? a : b; }
int bits(unsigned long x) { return __builtin_popcountl(x) + __builtin_ctzl(x); }
long absolute(long x) { return x < 0 ? -x : x; }
int add(int a, int b) { return a + b; }
'''


@unittest.skipUnless(sys.platform == 'darwin' and shutil.which('xcrun'), 'needs Xcode (clang, llvm-objdump)')
class CpuScan(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = Path(tempfile.mkdtemp(prefix='cpu-scan-'))
        (cls.tmp / 'c.c').write_text(SOURCE)
        cls.obj = {}
        for cpu in ('apple-a20', 'apple-m3'):
            o = cls.tmp / f'{cpu}.o'
            subprocess.run(['xcrun', '-sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios27.2', f'-mcpu={cpu}', '-O2', '-c', str(cls.tmp / 'c.c'), '-o', str(o)], check=True)
            cls.obj[cpu] = o

    @classmethod
    def tearDownClass(cls): shutil.rmtree(cls.tmp, ignore_errors=True)

    def test_finds_cssc_in_the_a20_build(self):
        found, n = cpu_scan.scan(self.obj['apple-a20'], 'apple-m3')
        self.assertGreater(n, 0)
        for m in ('smax', 'umin', 'cnt', 'ctz', 'abs'): self.assertIn(m, found, f'{m} (CSSC) not found: {dict(found)}')
        self.assertEqual(cpu_scan.main(['--cpu', 'apple-m3', str(self.obj['apple-a20'])]), 1)

    def test_none_in_the_m3_build(self):
        found, n = cpu_scan.scan(self.obj['apple-m3'], 'apple-m3')
        self.assertGreater(n, 0)
        self.assertEqual(dict(found), {})
        self.assertEqual(cpu_scan.main(['--cpu', 'apple-m3', str(self.obj['apple-m3'])]), 0)

    def test_the_a20_build_is_clean_for_the_a20(self):
        self.assertEqual(dict(cpu_scan.scan(self.obj['apple-a20'], 'apple-a20')[0]), {})

    def test_dav1d_sve_kernels_are_reported_not_counted(self):   # no Apple target turns them on (cpu_scan.NEVER_RUN); the same instructions elsewhere count
        asm = self.tmp / 'k.S'
        asm.write_text('.arch armv9-a+sve2\n.text\n.globl _blend_plain\n_blend_plain:\n  ptrue p0.b\n  ret\n'   # first: an object's first label can read as ltmp0
                       '.globl _put_8tap_sve2\n_put_8tap_sve2:\n  ptrue p0.b\n  ret\n')
        o = self.tmp / 'k.o'
        subprocess.run(['xcrun', '-sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios27.2', '-c', str(asm), '-o', str(o)], check=True)
        skipped = __import__('collections').Counter()
        found, _ = cpu_scan.scan(o, 'apple-m3', skipped)
        self.assertEqual(dict(found), {'ptrue': 1}, 'the plain function\'s SVE counts')
        self.assertEqual(dict(skipped), {'put_8tap_sve2': 1})

    def test_run_guarded_functions_are_reported_not_counted(self):   # dm_ssve_copy runs only on a CPU with SME2 (cpu_scan.RUN_GUARDED; GitHub issue #2)
        asm = self.tmp / 'g.S'
        asm.write_text('.arch armv9-a+sme2\n.text\n.globl _copy_plain\n_copy_plain:\n  rdsvl x0, #1\n  ret\n'
                       '.globl _dm_ssve_copy\n_dm_ssve_copy:\n  rdsvl x0, #1\n  ret\n')
        o = self.tmp / 'g.o'
        subprocess.run(['xcrun', '-sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios27.2', '-c', str(asm), '-o', str(o)], check=True)
        skipped = __import__('collections').Counter()
        found, _ = cpu_scan.scan(o, 'apple-m3', skipped)
        self.assertEqual(dict(found), {'rdsvl': 1}, 'the unguarded function\'s SME counts')
        self.assertEqual(dict(skipped), {'dm_ssve_copy': 1})

    def test_sections_digest_the_bytes(self):
        secs = cpu_scan.sections(self.obj['apple-m3'])
        text = [s for s in secs if s[1] == '__text']
        self.assertEqual(len(text), 1)
        self.assertGreater(text[0][2], 0)
        same = cpu_scan.sections(self.obj['apple-m3'])
        self.assertEqual(secs, same)
        other = dict(((s[0], s[1]), s[3]) for s in cpu_scan.sections(self.obj['apple-a20']))
        self.assertNotEqual(other[(text[0][0], '__text')], text[0][3], 'the A20 build compiles other instructions')

    def test_not_a_mach_o(self):
        p = self.tmp / 'not.bin'; p.write_bytes(b'\0' * 64)
        with self.assertRaises(ValueError): cpu_scan.sections(p)


if __name__ == '__main__': unittest.main()
