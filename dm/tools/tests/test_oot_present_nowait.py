"""Ocarina of Time v131072's present without the GPU wait (dm/games/0400486024DEC000/patches.py present_nowait, DM_OOT_PRESENT_NOWAIT; Zelda Ghidra study 2026-11-28, E9): the
Presentation Thread's load of its GPU-completion gate (ldrb w8,[x19,#0x228] at main+0x570478) goes to a stub that reads state +0x2a0 and gives 0 while it is set, the gate's byte
otherwise. The layout is checked without game files; on an arm64 Mac the stub's words run natively (clang) with the state word and the gate byte in memory."""
import contextlib
import importlib.util
import io
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import ADRP, B   # noqa: E402

spec = importlib.util.spec_from_file_location('oot_patches', Path(__file__).resolve().parents[2] / 'games/0400486024DEC000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

AREA, STATE, BUILD = 0x5000000, 0x4ea4000, 'e0f3ccfaf50065ae4ea01eb5aeb13b1a'


def build(state=STATE, envs=None):
    """Run present_nowait against a recording context: (words emitted at AREA, {site: (words, why)}, {site: original hex}); envs gets the switches it declares (ctx.env)."""
    words, puts, sites = [], {}, {}
    envs = [] if envs is None else envs
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=state, env=lambda *a: envs.append(a))
    patch.present_nowait(ctx)
    return words, puts, sites


class Layout(unittest.TestCase):
    def test_the_gate_load_goes_to_the_stub_and_back(self):
        words, puts, _ = build()
        self.assertEqual(list(puts), [patch.nowait_site], 'one site written: the gate load')
        (b,), why = puts[patch.nowait_site]
        self.assertEqual(b & 0xfc000000, 0x14000000, 'a plain b: the stub returns by a branch')
        self.assertEqual(patch.nowait_site + (((b & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4, AREA)
        self.assertIn('DM_OOT_PRESENT_NOWAIT', why)
        self.assertEqual(words[0], ADRP(16, AREA, STATE), 'x16: the state page')
        self.assertEqual(tuple(words[1:4]), patch.nowait_stub)
        self.assertEqual(words[4], B(AREA + 16, patch.nowait_back), 'switched: back to the compare with w8 0')
        self.assertEqual(words[5], 0x3948a268, 'otherwise the original load')
        self.assertEqual(words[6], B(AREA + 24, patch.nowait_back))
        self.assertEqual(patch.nowait_back, patch.nowait_site + 4)
        self.assertEqual(patch.nowait_stub[0], 0xb9400000 | (patch.nowait_state // 4) << 10 | 16 << 5 | 17, 'ldr w17,[x16,#0x2a0]')
        self.assertEqual(patch.nowait_stub[1] >> 5 & 0x7ffff, 3, 'cbz to the original load, three words on')

    def test_the_build_is_checked_where_it_is_read(self):
        _, _, sites = build()
        self.assertEqual(sites[patch.nowait_site], struct.pack('<I', 0x3948a268).hex(), 'the original gate load is asserted')
        for at in (0x570474, 0x57047c, 0x570480, 0x57049c, 0x57051c): self.assertIn(at, sites, f'main+{at:#x} is asserted before the stub is written')
        self.assertEqual(sites[0x57051c], '314adb94', 'the 1 ms SleepThread poll the switch skips')
        envs = []; build(envs=envs)
        self.assertEqual(envs, [('DM_OOT_PRESENT_NOWAIT', patch.nowait_state, 0, 1, 1)], 'a game switch of this main (ctx.env): 0 or 1, 0 by default; the loader writes it from the ENV row')
        self.assertFalse(getattr(patch, 'CAPABILITIES', {}), 'no capability of its own: the ENV row is the switch')
        self.assertEqual(list(patch.STUBS), [BUILD])

    def test_only_x16_x17_w8(self):
        for w in patch.nowait_stub:
            if w & 0xffc00000 == 0xb9000000: self.fail('no store')
        self.assertEqual({w & 31 for w in patch.nowait_stub}, {17, 8}, 'writes only w17 and w8 (cbz names w17)')

    def test_no_state_page_leaves_it_out(self):
        # an off-by-default experiment never stops the rewrite: without the frame step's state page nothing is asserted, emitted or written
        envs = []
        with contextlib.redirect_stdout(io.StringIO()) as out: words, puts, sites = build(state=0, envs=envs)
        self.assertEqual((words, puts, sites, envs), ([], {}, {}, []))
        self.assertIn('[RED]', out.getvalue())


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stub natively on an arm64 Mac')
class Run(unittest.TestCase):
    def test_gate(self):
        # x16 = the state page, x19 = the framework object; the stub's two branches back become branches to the same label
        body = ''.join(f' .long 0x{w:08x}\n' for w in patch.nowait_stub)
        asm = ('.text\n.globl _call_gate\n.p2align 2\n_call_gate:\n stp x19,x30,[sp,#-16]!\n mov x16,x0\n mov x19,x1\n mov w17,#0x7777\n'
               + body + ' b 1f\n .long 0x3948a268\n1:\n mov w0,w8\n ldp x19,x30,[sp],#16\n ret\n')
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint32_t call_gate(uint8_t *state, uint8_t *fw);
int main(void) {
    static uint8_t state[0x1000], fw[0x400];
    for (int sw = 0; sw < 3; sw++) for (int gate = 0; gate < 3; gate++) {
        uint32_t v = sw == 2 ? 0x10000u : (uint32_t)sw; memcpy(state + 0x2a0, &v, 4); fw[0x228] = (uint8_t)gate;
        printf("%d %d %u\n", sw, gate, call_gate(state, fw));
    }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'g.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 'g.S'), '-o', str(Path(d) / 'g')], check=True)
            out = subprocess.run([str(Path(d) / 'g')], check=True, capture_output=True, text=True).stdout.split('\n')
        rows = [tuple(map(int, line.split())) for line in out if line]
        self.assertEqual(len(rows), 9)
        for sw, gate, got in rows: self.assertEqual(got, 0 if sw else gate, f'switch {sw}, gate byte {gate}')


if __name__ == '__main__':
    unittest.main()
