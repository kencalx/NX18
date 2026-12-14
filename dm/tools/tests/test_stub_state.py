"""The switch page of a main's STUBS without a frame step (switches = True on its STUBS function; dm/tools/patch_nso.py SW_WANT, "Stubs", loader.c install_switch_page; Donkey
Kong Bananza v458752's preset trades): the rewriter, run on a small synthetic main with a profile of its own, gives the page after the key page, hands it to the stubs as ctx.state
and writes it as SWITCH_STATE_OFF with the ENV rows (no FPS_STATE_OFF); a ctx.env with no page stops the rewrite; and the present ticks the switches whether or not the main has a
frame step's page. No game files."""
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS)); sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_nso_match import image   # noqa: E402

BID = '5a' * 16   # a build ID no profile has
NOP, RET = 0xd503201f, 0xd65f03c0
PATCHES = '''from nso_asm import ADRP, B
def stubs(ctx):
    ctx.env('DM_TEST_STUB_STATE_SW', 0x300, 0, 1, 1)   # no red-line guard on purpose: fs_env is the net
    ctx.site(0x104, 'c0035fd6')   # ret
    start = ctx.here(); ctx.emit(ADRP(16, start, ctx.state)); ctx.emit(0xb9430210); ctx.emit(0xd65f03c0)   # ldr w16,[x16,#0x300]; ret
    ctx.put(0x104, [B(0x104, start)], 'a switch read from the state page')
STUBS = {%r: stubs}
''' % BID


def nro():
    """a main of one function (main+0x100: nop; ret) as an NRO with the build ID BID (the recipe of test_jump_guarded.Driver)"""
    raw = image({0x100: [NOP, RET]})
    raw[0x1100:0x111c] = raw[0x20:0x3c]; struct.pack_into('<I', raw, 4, 0x1100)
    struct.pack_into('<ii', raw, 0x1110, 0x3000 - 0x1100, 0x300c + 8 - 0x1100)
    raw[0x10:0x14] = b'NRO0'; struct.pack_into('<I', raw, 0x18, len(raw))
    struct.pack_into('<6I', raw, 0x20, 0, 0x1000, 0x1000, 0x2000, 0x3000, 0x1000); struct.pack_into('<I', raw, 0x38, 0)
    raw[0x40:0x50] = bytes.fromhex(BID)
    return raw


def rewrite(switches):
    """patch_nso.py on the main with a profile whose patches.py has the stub (asking for a switch page when asked): (the run, the fixups table's header rows, the patched image)"""
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp); (t / 'profiles/0100000000ABC000').mkdir(parents=True)
        (t / 'profiles/0100000000ABC000/patches.py').write_text(PATCHES + ('stubs.switches = True\n' if switches else ''))
        (t / 'out').mkdir(); src = t / 'main.nro'; src.write_bytes(nro())
        env = {k: v for k, v in os.environ.items() if k not in ('DM_GAME', 'DM_GAMES_FIRST')} | {'DM_GAMES_DIR': str(t / 'profiles'), 'DM_REWRITE_J': '1'}
        run = subprocess.run([sys.executable, str(TOOLS / 'patch_nso.py'), str(src), str(t / 'out'), 'main'], env=env, capture_output=True, text=True)
        fx = t / 'out/main.fixups.tsv'
        hdr = dict(line[2:].split('\t', 1) for line in fx.read_text().splitlines() if line.startswith('# ')) if fx.exists() else {}
        bin_ = t / 'out/main.patched.bin'
        return run, hdr, bin_.read_bytes() if bin_.exists() else b''


class Rewrite(unittest.TestCase):
    def test_the_page_after_the_key_page_with_its_rows(self):
        run, hdr, img = rewrite(True)
        self.assertEqual(run.returncode, 0, run.stdout[-3000:] + run.stderr[-3000:])
        page, key = int(hdr['SWITCH_STATE_OFF'], 16), int(hdr['KEY_PAGE_OFF'], 16)
        self.assertEqual(page, key + int(hdr['KEY_PAGE_SIZE'], 16), 'the page after the key page')
        self.assertNotIn('FPS_STATE_OFF', hdr, 'no frame step page: the host keeps the game\'s own pacing')
        self.assertGreaterEqual(int(hdr['PATCH_OFF'], 16), page + 0x4000, 'the patch area starts after the page')
        self.assertEqual(hdr.get('ENV:DM_TEST_STUB_STATE_SW:0:1:1'), '0x300')
        w, = struct.unpack_from('<I', img, 0x104)
        self.assertEqual(w & 0xfc000000, 0x14000000, 'the site branches to its stub')
        d = w & 0x3ffffff; d -= (d & 0x2000000) << 1; start = 0x104 + 4 * d
        adrp, ldr = struct.unpack_from('<2I', img, start)
        imm = ((adrp >> 29) & 3) | ((adrp >> 5) & 0x7ffff) << 2; imm -= (imm & 0x100000) << 1
        self.assertEqual(adrp & 0x9f00001f, 0x90000010, 'adrp x16')
        self.assertEqual((start & ~0xfff) + (imm << 12), page, "ctx.state is the page's offset")
        self.assertEqual(ldr, 0xb9430210)

    def test_a_switch_without_a_page_stops_the_rewrite(self):   # STUBS with ctx.env but no switch page and no frame step: ctx.state 0, the stub would read the image's first page
        run, hdr, _ = rewrite(False)
        self.assertNotEqual(run.returncode, 0, 'the rewrite went on with ctx.state 0')
        self.assertIn('game switch DM_TEST_STUB_STATE_SW: the main has no state page', run.stdout + run.stderr)
        self.assertNotIn('SWITCH_STATE_OFF', hdr)


class Present(unittest.TestCase):
    def test_the_present_ticks_the_switches_without_a_frame_step(self):   # a switch page leaves dm_fps_state NULL, so the tick must not wait for it
        nvn = (TOOLS.parent / 'gfx/nvn/hle_nvn.c').read_text(encoding='utf-8')
        present = nvn[nvn.index('NVN(nvnQueuePresentTexture, void'):]
        present = present[:present.index('\n}\n')]
        line = next(ln for ln in present.splitlines() if 'dm_state_env_tick(o->presents)' in ln)
        self.assertNotIn('dm_fps_state', line.split('dm_state_env_tick')[0], line)
        loader = (TOOLS.parent / 'host/loader.c').read_text(encoding='utf-8')
        apply = loader[loader.index('void dm_fps_state_apply(void) {'):]
        self.assertRegex(apply[:apply.index('\n}\n')], r'if \(!dm_fps_state\)\s*\{[^}]*DM_RENDER_SCALE[^}]*state_env_apply\(ENV_START\);\s*return;\s*\}', 'a switch page is written when the game starts too')


if __name__ == '__main__':
    unittest.main()
