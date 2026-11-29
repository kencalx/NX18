"""Monster Hunter Rise's frame limiter sleep (dm/games/0100B04011742000/patches.py limit_sleep, DM_MHR_LIMIT_SLEEP; NX18-X2.0 s1-ghidra-2026-11-29.md E5). Its layout, ENV rows and asserted words are checked without game files (the stub against its own word table); on an arm64 Mac its arithmetic runs natively."""
import importlib.util
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import types
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))


def load(tid):
    spec = importlib.util.spec_from_file_location(f'p_{tid}', TOOLS.parent / f'games/{tid}/patches.py')
    assert spec is not None and spec.loader is not None
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m


mhr = load('0100B04011742000')
AREA, STATE = 0x7f10000, 0x7f00000


def build(fn, text):
    """Run a STUBS function against a recording context; text: {offset: word} the asserted words read from (orig_words)"""
    words, puts, sites, envs = [], {}, {}, []
    def orig(off, n): return [text[off + 4 * i] for i in range(n)]
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=STATE, env=lambda *a: envs.append(a), area=lambda a: None, orig_words=orig)
    fn(ctx)
    return words, puts, sites, envs


def target(frm, w):
    assert w & 0x7c000000 == 0x14000000
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


def at(words, a): return words[(a - AREA) // 4]


def mhr_text():
    t = dict(mhr.limit_context)
    for i, w in enumerate(mhr.wrapper_words): t[mhr.sleep_wrapper + 4 * i] = w
    t[mhr.sleep_wrapper + 0x28] = mhr.B(mhr.sleep_wrapper + 0x28, 0x7d42b10)
    return t


class MHR(unittest.TestCase):
    def test_layout(self):
        words, puts, sites, envs = build(mhr.mhr_stubs, mhr_text())
        self.assertEqual(envs, [('DM_MHR_LIMIT_SLEEP', 0x300, 1, 1, 1)])
        self.assertEqual((sites[mhr.thr_site], sites[mhr.sleep_site]), ('0a10601e', '20008052'))
        (b,), _ = puts[mhr.thr_site]; t = target(mhr.thr_site, b)
        self.assertEqual([at(words, t + 4 * i) for i in (2, 3, 4)], [mhr.fmov_d10_2, 0x34000051, mhr.fmov_d10_half])
        self.assertEqual(target(t + 20, at(words, t + 20)), mhr.thr_site + 4)
        (b,), _ = puts[mhr.sleep_site]; s = target(mhr.sleep_site, b)
        self.assertEqual(at(words, s + 8), 0x34000191, 'off: to the shipped mov w0,#1')
        self.assertEqual(target(s + 48, at(words, s + 48) & ~0x80000000 | 0x14000000), 0x7d42b10, 'bl the PLT stub the wrapper\'s tail branch names')
        self.assertEqual(target(s + 52, at(words, s + 52)), mhr.loop_head)
        self.assertEqual(at(words, s + 56), mhr.mov_w0_1); self.assertEqual(target(s + 60, at(words, s + 60)), mhr.sleep_site + 4)
        bad = mhr_text(); bad[mhr.sleep_wrapper + 8] ^= 1
        with self.assertRaises(AssertionError): build(mhr.mhr_stubs, bad)


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Run(unittest.TestCase):
    def run_c(self, asm, src):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 's')], check=True)
            return subprocess.run([str(Path(d) / 's')], check=True, capture_output=True, text=True).stdout.split('\n')

    def test_mhr_ns(self):   # the sleep the stub asks for: the milliseconds left (d0) x 1e6 less 0.3 ms, at least 0
        words, puts, _, _ = build(mhr.mhr_stubs, mhr_text())
        (b,), _ = puts[mhr.sleep_site]; s = (target(mhr.sleep_site, b) - AREA) // 4
        body = ''.join(f' .long 0x{w:08x}\n' for w in words[s + 3:s + 12])   # movz .. bic
        asm = '.text\n.p2align 2\n.globl _ns\n_ns:\n' + body + ' ret\n'
        src = r'''#include <stdint.h>
#include <stdio.h>
extern int64_t ns(double left_ms);
int main(void) { double v[] = {0.5, 1.0, 2.0, 16.0, 33.0, 0.2}; for (int k = 0; k < 6; k++) printf("%g %lld\n", v[k], (long long)ns(v[k])); return 0; }
'''
        rows = {float(a): int(b) for a, b in (line.split() for line in self.run_c(asm, src) if line)}
        self.assertEqual(rows, {0.5: 200000, 1.0: 700000, 2.0: 1700000, 16.0: 15700000, 33.0: 32700000, 0.2: 0})


if __name__ == '__main__':
    unittest.main()
