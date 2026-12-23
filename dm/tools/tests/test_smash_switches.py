"""Super Smash Bros. Ultimate's nopus poll (dm/games/01006A800016E000/patches.py opus_poll, DM_SMASH_OPUS_POLL_US; NX18-X2.0 s1-ghidra-2026-11-29.md E1). Its layout, ENV rows and asserted words are checked without game files (the stub against its own word table); on an arm64 Mac its arithmetic runs natively."""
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


smash = load('01006A800016E000')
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


def smash_text():
    t = {}
    for s in smash.opus_sleeps: t[s + 8] = smash.BL(s + 8, smash.opus_plt)
    return t


class Smash(unittest.TestCase):
    def test_layout(self):
        words, puts, sites, envs = build(smash.smash_stubs, smash_text())
        self.assertTrue(smash.smash_stubs.switches)
        self.assertEqual(envs, [('DM_SMASH_OPUS_POLL_US', 0x300, 4000, 1000, 10000)], '4 ms by default (efficiency on in tests); 0 or 1000 = as shipped')
        self.assertEqual(set(sites), set(smash.opus_sleeps) | {s for s, _ in smash.aspect_w_sites} | {smash.aspect_x_lo_site[0], smash.aspect_x_hi_site[0]})
        for k, s in enumerate(smash.opus_sleeps):
            self.assertEqual(sites[s], '00488852e001a072', 'the mov / movk asserted')
            (b,), _ = puts[s]; start = target(s, b)
            self.assertEqual(start, AREA + 32 * k)
            self.assertEqual(target(start + 28, at(words, start + 28)), s + 8, 'back onto the bl')
        bad = smash_text(); bad[smash.opus_sleeps[1] + 8] ^= 1
        with self.assertRaises(AssertionError): build(smash.smash_stubs, bad)


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Run(unittest.TestCase):
    def run_c(self, asm, src):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 's')], check=True)
            return subprocess.run([str(Path(d) / 's')], check=True, capture_output=True, text=True).stdout.split('\n')

    def test_smash_ns(self):   # w0 for each switch value: 1,000,000 at 0, else us x 1000; x0's upper half cleared (SleepThread takes x0), the flags kept
        words, _, _, _ = build(smash.smash_stubs, smash_text())
        stub = words[:8]; stub[0] = 0xaa0203f0; stub[7] = 0x14000001   # mov x16,x2 (the page); the b back → the next instruction
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        asm = '.text\n.p2align 2\n.globl _ns\n_ns:\n msr nzcv,x1\n mov x0,#-1\n' + body + ' mrs x9,nzcv\n str x9,[x3]\n ret\n'
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint64_t ns(uint64_t unused, uint64_t nzcv, uint8_t *page, uint64_t *flags);
int main(void) {
    static uint8_t page[0x1000]; uint32_t us[] = {0, 1000, 4000, 10000};
    for (int k = 0; k < 4; k++) { memcpy(page + 0x300, &us[k], 4); uint64_t f = 0, n = (uint64_t)(k + 3) << 28; printf("%u %llu %d\n", us[k], (unsigned long long)ns(0, n, page, &f), f == n); }
    return 0;
}
'''
        rows = {int(a): (int(b), int(c)) for a, b, c in (line.split() for line in self.run_c(asm, src) if line)}
        self.assertEqual(rows, {0: (1000000, 1), 1000: (1000000, 1), 4000: (4000000, 1), 10000: (10000000, 1)})


if __name__ == '__main__':
    unittest.main()
