"""Star Fox's socket monitor poll (dm/games/0400E88025B1A000/patches.py sockmon, DM_SF_SOCKMON_MS), its diagnostic gate (DM_SF_DRS_LOG: OBS_DRS_SCALE at the DRS update;
dm/host/hle_gamelog.c) and Pokopia's allocator retries (the profile's alloc_retry_lr, dm/host/hle_thread.c alloc_retry_note, DM_ALLOC_RETRY_LOG; the sleeps' words checked by its
patches.py). Ghidra study 2026-11-28, E10 and section 2. The layout and the gate number (decoded as the host decodes it) are checked without game files; on an arm64 Mac the
socket stub runs natively."""
import importlib.util
from pathlib import Path
import platform
import re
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


sf, pk = load('0400E88025B1A000'), load('0400A3A01EE4C000')
DM_H = (TOOLS.parent / 'host/dm.h').read_text()
AREA, STATE = 0xf120000, 0xf104000


def obs_number(name):
    m = re.search(rf'\b{name} = (\d+)', DM_H)
    assert m, f'{name} is not in dm/host/dm.h'
    return int(m[1])


def build(fn, orig=None):
    words, puts, sites, envs, areas = [], {}, {}, [], []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=STATE, env=lambda *a: envs.append(a), area=areas.append)
    if orig: ctx.orig_words = orig
    fn(ctx)
    return words, puts, sites, envs, areas


def target(frm, w):
    assert w & 0xfc000000 == 0x14000000
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


class StarFox(unittest.TestCase):
    def test_sockmon_layout(self):
        text = dict(sf.sockmon_context)
        words, puts, sites, envs, areas = build(sf.sf_stubs, orig=lambda off, n: [text[off]])
        self.assertTrue(sf.sf_stubs.switches)
        self.assertEqual(envs, [('DM_SF_SOCKMON_MS', 0x300, 100, 16, 1000), ('DM_SF_DRS_MARGIN', 0x304, 3, 1, 8)], '100 ms by default; 0 or 16 = the game\'s 16.67 ms; the DRS margin in its own word')
        self.assertEqual(areas, [sf.sockmon_site, sf.drs_site], 'the patch area that reaches each site (the text is longer than a branch reaches)')
        self.assertEqual(sites[sf.sockmon_site], 'c01fa072'); self.assertEqual(set(sites) - {sf.sockmon_site}, {at for at, _ in sf.drs_context})
        (b,), why = puts[sf.sockmon_site]; self.assertEqual(target(sf.sockmon_site, b), AREA)
        self.assertEqual(words[2], sf.sockmon_movk); self.assertEqual(target(AREA + 32, words[8]), sf.sockmon_site + 4)
        with self.assertRaises(AssertionError): build(sf.sf_stubs, orig=lambda off, n: [text[off] ^ 1])

    def test_drs_gate(self):
        (at, num, word, why), = sf.OBS[sf.sf_main]
        self.assertEqual((at, word), (0xb45ae74, 'aa0003f3'))
        self.assertEqual(num & 0xff, obs_number('OBS_DRS_SCALE'))
        self.assertEqual((num >> 8) * 16, 0x451ea0, "the host reads the pair at x0 + param * 16")
        self.assertLess(num, 1 << 31, 'fits the gate table\'s int')


class Pokopia(unittest.TestCase):
    def test_alloc_retry_lr(self):   # the profile names each retry sleep by its return address, the bl after the mov / movk (+ 12); no gate is left
        row = next(l.split('\t')[1] for l in (TOOLS.parent / 'games/0400A3A01EE4C000/game.tsv').read_text().splitlines() if l.startswith('alloc_retry_lr\t'))
        build, offs = row.split(':')
        self.assertEqual(build, pk.pk_main)
        self.assertEqual([int(x, 16) for x in offs.split(',')], [at + 12 for _, at, _ in pk.alloc_retries])
        self.assertNotIn(pk.pk_main, getattr(pk, 'OBS', {}), 'the retired OBS_ALLOC_RETRY gates are gone')
        self.assertIsNone(re.search(r'\bOBS_ALLOC_RETRY\b', DM_H), 'gate number 28 is retired')

    def test_retry_words_checked(self):
        def text(off, n):
            fn, at, reg = next(r for r in pk.alloc_retries if r[1] == off)
            return [0x52884800, 0x72a001e0, 0x94000000 | ((pk.sleep_plt - (at + 8)) >> 2 & 0x3ffffff), 0x11000400 | reg << 5 | reg][:n]
        ctx = types.SimpleNamespace(orig_words=text); pk.alloc_retry_words(ctx)
        ctx = types.SimpleNamespace(orig_words=lambda off, n: [w ^ (1 << 5) for w in text(off, n)])
        with self.assertRaises(AssertionError): pk.alloc_retry_words(ctx)


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stub natively on an arm64 Mac')
class Run(unittest.TestCase):
    def test_sockmon(self):
        text = dict(sf.sockmon_context)
        words, _, _, _, _ = build(sf.sf_stubs, orig=lambda off, n: [text[off]])
        stub = words[:9]; stub[0] = 0xaa0003f0; stub[8] = 0x14000001   # mov x16,x0; the b back → the next instruction
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        asm = '.text\n.p2align 2\n.globl _ns\n_ns:\n msr nzcv,x1\n mov x0,#-1\n mov w0,#0x4d90\n mov x16,x2\n' + body.replace('0xaa0003f0', '0xaa0203f0', 1) + ' mrs x9,nzcv\n str x9,[x3]\n ret\n'
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint64_t ns(uint64_t unused, uint64_t nzcv, uint8_t *page, uint64_t *flags);
int main(void) {
    static uint8_t page[0x1000]; uint32_t ms[] = {0, 16, 17, 100, 1000};
    for (int k = 0; k < 5; k++) { memcpy(page + 0x300, &ms[k], 4); uint64_t f = 0, n = (uint64_t)(k + 3) << 28; printf("%u %llu %d\n", ms[k], (unsigned long long)ns(0, n, page, &f), f == n); }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 's')], check=True)
            out = subprocess.run([str(Path(d) / 's')], check=True, capture_output=True, text=True).stdout.split('\n')
        rows = {int(a): (int(b), int(c)) for a, b, c in (line.split() for line in out if line)}
        self.assertEqual(rows, {0: (16666000, 1), 16: (16666000, 1), 17: (17000000, 1), 100: (100000000, 1), 1000: (1000000000, 1)}, 'the sleep in ns, x0 whole; the flags kept')


if __name__ == '__main__':
    unittest.main()
