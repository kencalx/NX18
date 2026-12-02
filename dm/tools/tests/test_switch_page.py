"""The switch page and the interval floor (patch_nso.py SW_WANT, "Interval floor"; loader.c install_switch_page; hle_nvn.c interval_floor_tick). The real rewriter runs on a small module
named main, from a copy of dm/tools beside a profile of its own: a STUBS function that asks for a switch page (switches = True) and declares a game switch, and the profile's
interval_floor naming the module's ldp. The fixups table then names a switch page (SWITCH_STATE_OFF, never FPS_STATE_OFF), its ENV row and the floor's word; the ldp's site
branches to the floor stub, and on an arm64 Mac the stub's words run natively: min = max(min, floor) for floors 0 (none yet), 1 and 2, max and the flags kept."""
import os
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))   # its sibling test module, also when the file runs alone
from test_nso_match import image, RET   # noqa: E402

REPO = Path(__file__).resolve().parents[3]
BID = '5eed5eed5eed5eed5eed5eed5eed5eed'
LDP = 0x29402e88   # ldp w8, w11, [x20]   (Wonder S2's controller, main+0x1bbf54)
WORDS = [LDP, 0x0b0b0100, RET]   # add w0, w8, w11
PATCHES = '''
def stubs(ctx):
    ctx.env('DM_TEST_SWITCH', 0x300, 1, 1, 1)
stubs.switches = True
STUBS = {'%s': stubs}
BINDING = []
''' % BID


def module():   # one function at 0x100, an NRO as test_counter_gates.py makes it, with the build ID the profile names
    raw = image({0x100: WORDS})
    raw[0x1100:0x111c] = raw[0x20:0x3c]
    struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x3014 - 0x1100)
    raw[0x10:0x14] = b'NRO0'
    struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000)
    raw[0x40:0x50] = bytes.fromhex(BID)
    return raw


def rewrite(tsv, patches=PATCHES):
    """patch_nso.py, run from a copy of dm/tools (symlinks) whose ../games holds only the profile TEST (game.tsv, patches.py) → {output file: bytes}"""
    with tempfile.TemporaryDirectory() as tmp:
        tools, prof = Path(tmp) / 'dm/tools', Path(tmp) / 'dm/games/TEST'
        tools.mkdir(parents=True); prof.mkdir(parents=True)
        for f in (REPO / 'dm/tools').iterdir():
            if f.name != 'tests': (tools / f.name).symlink_to(f)
        (prof / 'game.tsv').write_text(tsv); (prof / 'patches.py').write_text(patches)
        out = Path(tmp) / 'out'; out.mkdir()
        src = Path(tmp) / 'main.nro'; src.write_bytes(module())
        run = subprocess.run([sys.executable, str(tools / 'patch_nso.py'), str(src), str(out), 'main'], env=os.environ | {'DM_GAME': 'TEST', 'DM_GAMES_DIR': ''},
                             capture_output=True, text=True)
        if run.returncode: raise AssertionError(run.stdout + run.stderr)
        return {f.name: f.read_bytes() for f in out.iterdir()}


def fixups(files):
    return dict(line[2:].split('\t') for line in files['main.fixups.tsv'].decode().splitlines() if line.startswith('# '))


def stub_words(files):   # the floor stub the site branches to: (its start, its words up to the branch back)
    code = files['main.patched.bin']; fx = fixups(files)
    b = struct.unpack_from('<I', code, 0x100)[0]
    assert b & 0xfc000000 == 0x14000000, f'the site is not a branch: {b:#x}'
    start = 0x100 + ((((b & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)
    assert start >= int(fx['PATCH_OFF'], 16)
    words = []
    while True:
        w = struct.unpack_from('<I', code, start + 4 * len(words))[0]
        if w & 0xfc000000 == 0x14000000: break
        words.append(w)
    back = start + 4 * len(words) + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)
    return start, words, back


class Layout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.files = rewrite(f'interval_floor\t{BID}:0x100:{LDP:08x}\n')
        cls.fx = fixups(cls.files)

    def test_a_switch_page_not_a_state_page(self):
        self.assertNotIn('FPS_STATE_OFF', self.fx, 'the host would take the main for one with a frame step')
        page = int(self.fx['SWITCH_STATE_OFF'], 16)
        self.assertEqual(page, int(self.fx['KEY_PAGE_OFF'], 16) + 0x4000, 'the page after the key page, where a state page would be')
        self.assertGreaterEqual(int(self.fx['PATCH_OFF'], 16), page + 0x1000, 'the patch area after it')
        self.assertEqual(self.fx['ENV:DM_TEST_SWITCH:1:1:1'], '0x300', "the STUBS' game switch, a row as a state page's")
        self.assertEqual(self.fx['INTERVAL_FLOOR'], '0xf8')

    def test_the_site_and_its_stub(self):
        start, words, back = stub_words(self.files)
        self.assertEqual(back, 0x104, 'back to the instruction after the ldp')
        self.assertEqual(words[0], LDP, "the game's ldp first")
        self.assertEqual(words[1] & 0x9f00001f, 0x90000010, 'adrp x16: the page')
        self.assertEqual(words[2:], [0xb940fa11, 0x4b080231, 0x131f7e30, 0x0a300231, 0x0b110108])   # ldr w17,[x16,#0xf8]; sub; asr; bic; add w8
        cuts = self.files['main.cuts.tsv'].decode()
        self.assertIn('0x100\t882e4029\t', cuts, 'the site listed with its original word')
        regs = set()
        for w in words[1:]: regs.add(w & 31)
        self.assertEqual(regs, {16, 17, 8}, 'writes only x16, x17 and the minimum (w8)')

    def test_no_floor_without_the_row_and_a_wrong_word_stops(self):
        quiet = PATCHES.replace("stubs.switches = True\n", '').replace("    ctx.env('DM_TEST_SWITCH', 0x300, 1, 1, 1)\n", '    pass\n')   # STUBS with no switch and no request
        files = rewrite('', quiet)
        fx = fixups(files)
        self.assertNotIn('SWITCH_STATE_OFF', fx); self.assertNotIn('INTERVAL_FLOOR', fx)
        self.assertNotIn('ENV:DM_TEST_SWITCH:1:1:1', fx, 'no page, no row (the loader would have nowhere to write it)')
        self.assertEqual(struct.unpack_from('<I', files['main.patched.bin'], 0x100)[0], LDP, 'the ldp as it was')
        with self.assertRaisesRegex(AssertionError, 'game switch DM_TEST_SWITCH: the main has no state page'):   # a switch without the request or the floor: no page, so the rewrite stops (fs_env)
            rewrite('', PATCHES.replace("stubs.switches = True\n", ''))
        with self.assertRaises(AssertionError): rewrite(f'interval_floor\t{BID}:0x100:29402e89\n')    # not the word at the site
        with self.assertRaises(AssertionError): rewrite(f'interval_floor\t{BID}:0x104:0b0b0100\n')   # not an ldp
        other = rewrite(f'interval_floor\t{"1" * 32}:0x100:{LDP:08x}\n', quiet)   # another build's row: nothing here
        self.assertNotIn('INTERVAL_FLOOR', fixups(other))


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stub natively on an arm64 Mac')
class Run(unittest.TestCase):
    def test_floor(self):
        _, words, _ = stub_words(rewrite(f'interval_floor\t{BID}:0x100:{LDP:08x}\n'))
        words[1] = 0xaa0103f0   # adrp x16 → mov x16, x1: the page the test passes
        body = ''.join(f' .long 0x{w:08x}\n' for w in words)
        asm = ('.text\n.globl _call_floor\n.p2align 2\n_call_floor:\n stp x19,x20,[sp,#-16]!\n mov x20,x0\n msr nzcv,x3\n'
               + body + ' mrs x9,nzcv\n str w8,[x2]\n str w11,[x2,#4]\n str x9,[x2,#8]\n ldp x19,x20,[sp],#16\n ret\n')
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern void call_floor(uint32_t *pair, uint8_t *page, uint64_t *out, uint64_t nzcv);
int main(void) {
    static uint8_t page[0x1000]; uint32_t mins[] = {1, 2, 3, 6};
    for (uint32_t floor = 0; floor < 3; floor++) for (int k = 0; k < 4; k++) {
        uint32_t pair[2] = {mins[k], 6}; memcpy(page + 0xf8, &floor, 4); uint64_t out[2]; uint64_t nzcv = (uint64_t)(k & 3) << 29 | (uint64_t)(floor & 1) << 31;
        call_floor(pair, page, out, nzcv);
        printf("%u %u %u %u %d\n", floor, mins[k], (uint32_t)out[0], (uint32_t)(out[0] >> 32), out[1] == nzcv);
    }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'f.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 'f.S'), '-o', str(Path(d) / 'f')], check=True)
            out = subprocess.run([str(Path(d) / 'f')], check=True, capture_output=True, text=True).stdout.split('\n')
        rows = [tuple(map(int, line.split())) for line in out if line]
        self.assertEqual(len(rows), 12)
        for floor, mn, got, mx, flags in rows:
            self.assertEqual(got, max(mn, floor), f'floor {floor}, min {mn}')
            self.assertEqual(mx, 6, 'the maximum as loaded'); self.assertTrue(flags, 'the flags kept')


class Wiring(unittest.TestCase):   # the parts no rewrite above runs: the present's tick of a switch page, and the build's rewrite key
    def test_the_present_ticks_a_switch_page_too(self):
        nvn = (REPO / 'dm/gfx/nvn/hle_nvn.c').read_text(encoding='utf-8')
        present = nvn[nvn.index('NVN(nvnQueuePresentTexture, void'):]
        present = present[:present.index('\n}\n')]
        line = next(ln for ln in present.splitlines() if 'dm_state_env_tick(o->presents)' in ln)
        self.assertNotIn('dm_fps_state', line.split('//')[0], 'a switch page has no frame step state page: its game switches would be written only at the start')

    def test_the_rewrite_key_takes_the_floor_row(self):
        # build_ipa_from_nsp.py reuses a rewrite while its inputs are unchanged; patch_nso.py reads interval_floor from the profile, so an edited row must rewrite again
        src = (REPO / 'scripts/build_ipa_from_nsp.py').read_text(encoding='utf-8')
        own = next(ln for ln in src.splitlines() if ln.lstrip().startswith('try: own = ['))
        self.assertIn("'interval_floor\\t'", own)


if __name__ == '__main__':
    unittest.main()
