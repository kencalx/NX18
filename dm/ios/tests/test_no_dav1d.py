"""dav1d is in every Mac build and not in the iPhone and iPad app.

Every supported iPhone and iPad (iPhone 18 on, iPad with M3 on) decodes AV1 in hardware, so the iOS build leaves dm/third_party/dav1d out: gen_build.py and compile_check.py
take the host's compile commands from dm/host/Makefile with NO_DAV1D=1, which drops dav1d's sources and library and passes -DDM_NO_DAV1D (hle_movie_av1.c: VideoToolbox only).
The Mac host keeps it, for the M1 and M2, which have no AV1 decoder. dm/host/tests t_codec_video_nodav1d checks the decoder's behaviour without it and that nothing there needs it."""
import re
import shlex
import shutil
import subprocess
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
HOST = REPO / 'dm/host'
GAME = '0400486024DEC000'


def commands(*extra):
    out = subprocess.run(['make', '-s', '-n', '-B', '-C', str(HOST), f'GAME={GAME}', 'dmhost', *extra], capture_output=True, text=True, check=True).stdout
    return [shlex.split(line) for line in out.splitlines() if line.lstrip().startswith('clang')]


def dav1d_args(lines): return [a for t in lines for a in t if 'dav1d' in a]


class NoDav1dOnIOS(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not shutil.which('make'): raise unittest.SkipTest('make required')

    def test_ios_commands_have_no_dav1d(self):
        lines = commands('MSL_SDK=iphoneos', 'NO_DAV1D=1')
        self.assertTrue(lines, 'no compile commands')
        self.assertEqual(dav1d_args(lines), [], 'dav1d in the iOS build')
        host = [t for t in lines if any(a.endswith('hle_movie_av1.c') for a in t)]
        self.assertEqual(len(host), 1)
        self.assertIn('-DDM_NO_DAV1D', host[0])
        link = [t for t in lines if '-o' in t and t[t.index('-o') + 1].endswith('/dmhost')]
        self.assertEqual(len(link), 1)
        self.assertFalse([a for a in link[0] if 'dav1d' in a])

    def test_mac_commands_keep_dav1d(self):
        lines = commands()
        self.assertTrue(any(a.endswith('.c') and 'third_party/dav1d/' in a for t in lines for a in t), 'no dav1d sources in the Mac build')
        link = [t for t in lines if '-o' in t and t[t.index('-o') + 1].endswith('/dmhost')]
        self.assertEqual(len(link), 1)
        self.assertIn('gen/dav1d/libdav1d.a', link[0])
        self.assertFalse(any('-DDM_NO_DAV1D' in t for t in lines))

    def test_ios_generators_pass_no_dav1d(self):
        for name in ('gen_build.py', 'compile_check.py'):
            with self.subTest(name=name):
                text = (REPO / 'dm/ios/tools' / name).read_text()
                calls = re.findall(r"\[\s*'make', '-s', '-n', '-B'[^\]]*\]", text)
                self.assertEqual(len(calls), 1, f'{name}: one make -n call')
                self.assertIn("'NO_DAV1D=1'", calls[0])


if __name__ == '__main__':
    unittest.main()
