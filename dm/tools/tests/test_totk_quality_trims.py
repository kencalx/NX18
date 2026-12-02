"""Tears of the Kingdom 1.4.3's preset picture trades (dm/games/0100F2C0115B6000/patches.py quality_trims): DM_TOTK_SHADOW_BLUR caps the screen-space shadow blur
repetitions read at main+0x286d85c, +0x286da8c and +0x286dbf0, and DM_TOTK_POSTFX turns SSAO (bit 0) and depth of field (bit 1) off at their readers, both from the state page
(ctx.env game switches, loader.c state_env_apply / dm_state_env_tick). The layout is checked without game files; with unicorn (optional) each stub runs on ARM64 from its site to the instruction after it, with the
switch at 0 (the original load, word for word), on and at other values."""
import importlib.util
from pathlib import Path
import struct
import sys
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import B   # noqa: E402
try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]   (optional: the runs are skipped without it)
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = arm = None

spec = importlib.util.spec_from_file_location('totk_patches', Path(__file__).resolve().parents[2] / 'games/0100F2C0115B6000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

BASE, AREA, STATE, OBJ, STACK = 0x10000000, 0x3c00000, 0x3d00000, 0x40000000, 0x40100000


def build():
    """quality_trims against a recording context: (words emitted at AREA, {site: (words, why)}, {site: original hex}, the game switches it declares)"""
    words, puts, sites, env = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                state=STATE, env=lambda *a: env.append(a))
    patch.quality_trims(ctx)
    return words, puts, sites, env


class Layout(unittest.TestCase):
    def test_every_site_is_asserted_and_branches_to_its_stub(self):
        words, puts, sites, env = build()
        want = {0x286d85c: '68a242b9', 0x286da8c: '68a242b9', 0x286dbf0: '68a242b9',   # ldr w8,[x19,#0x2a0]
                0x2867e48: '08005439', 0xf3840: '2a015439', 0xf6e48: '08015439',      # ldrb w8,[x0,#0x500]; ldrb w10,[x9,#0x500]; ldrb w8,[x8,#0x500]
                0xd7eec: '08686838'}                                                   # ldrb w8,[x0,x8]
        self.assertEqual(sites, want, 'each original word, checked before any site is written')
        self.assertEqual(set(puts), set(want))
        for site, (ws, why) in puts.items():
            self.assertEqual(len(ws), 1); self.assertEqual(ws[0] & 0xfc000000, 0x14000000, f'{site:#x}: a b to the stub')
            d = ws[0] & 0x3ffffff; d -= (d & 0x2000000) << 1; start = site + 4 * d
            i = (start - AREA) // 4
            self.assertIn(bytes.fromhex(want[site]), [struct.pack('<I', w) for w in words[i:i + 2]], f'{site:#x}: the stub runs the original load')
            self.assertTrue(any(words[j] == B(AREA + 4 * j, site + 4) for j in range(i, i + 8)), f'{site:#x}: back after the site')
            self.assertIn('as shipped', why)
        self.assertEqual(env, [('DM_TOTK_SHADOW_BLUR', 0x300, 0, 1, 16), ('DM_TOTK_POSTFX', 0x304, 0, 1, 15)], 'game switches, 0 (the game\'s own) by default')

    def test_only_the_build_they_were_found_in(self):
        self.assertEqual(patch.camera_build, '277178b7dba1b6d4949a84778d4abc58')
        patch.matched_frame_step(types.SimpleNamespace(build='another', others={}))   # no site, put or emit: a trim written here would raise


class Wiring(unittest.TestCase):   # the host side of ctx.env while the game runs (its loader logic: dm/host/tests/t_aspect.c state_env, t_state_env)
    def test_the_present_ticks_the_state_page_switches(self):
        dm = Path(__file__).resolve().parents[2]
        nvn = (dm / 'gfx/nvn/hle_nvn.c').read_text(encoding='utf-8')
        present = nvn[nvn.index('NVN(nvnQueuePresentTexture, void'):]
        present = present[:present.index('\n}\n')]
        self.assertIn('dm_state_env_tick(o->presents)', present, "a preset change in game reaches the stubs within about a second")
        self.assertIn('o->presents++', present)
        loader = (dm / 'host/loader.c').read_text(encoding='utf-8')
        apply = loader[loader.index('void dm_fps_state_apply(void) {'):]
        self.assertIn('state_env_apply(ENV_START);', apply[:apply.index('\n}\n')], 'written when the game starts')
        self.assertIn("f.write(f'# ENV:{n}:{d}:{lo}:{hi}", (dm / 'tools/patch_nso.py').read_text(encoding='utf-8'))


@unittest.skipIf(uc is None, 'optional ARM64 execution dependency: unicorn')
class Run(unittest.TestCase):
    def run_site(self, site, state, regs, mem=b''):
        """Run from the site's branch to site + 4: (registers x0..x30, NZCV, sp)"""
        assert uc is not None and arm is not None   # the class is skipped without unicorn
        words, puts, _, _ = build()
        u = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        for a, n in ((BASE + (site & ~0xfff), 0x2000), (BASE + AREA, 0x10000), (BASE + STATE, 0x1000), (OBJ, 0x2000), (STACK, 0x10000)):
            u.mem_map(a, n)
        u.mem_write(BASE + AREA, struct.pack(f'<{len(words)}I', *words))
        ws, _ = puts[site]; u.mem_write(BASE + site, struct.pack('<I', ws[0]))
        u.mem_write(BASE + STATE + 0x300, struct.pack('<2I', *state))
        u.mem_write(OBJ, mem or bytes(0x2000))
        for r in range(29): u.reg_write(arm.UC_ARM64_REG_X0 + r, regs.get(r, 0x1111 * (r + 1)))
        u.reg_write(arm.UC_ARM64_REG_SP, STACK + 0x8000); u.reg_write(arm.UC_ARM64_REG_NZCV, 0x60000000)   # Z and C set
        u.emu_start(BASE + site, BASE + site + 4, count=40)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_PC), BASE + site + 4)
        return [u.reg_read(arm.UC_ARM64_REG_X0 + r) for r in range(29)], u.reg_read(arm.UC_ARM64_REG_NZCV), u.reg_read(arm.UC_ARM64_REG_SP)

    def test_shadow_blur_cap(self):
        for site in patch.shadow_blur_reads:
            for count in (0, 1, 2, 3):
                for cap, want in ((0, count), (1, min(count, 1)), (2, min(count, 2)), (5, count)):
                    mem = bytearray(0x2000); struct.pack_into('<I', mem, 0x2a0, count)
                    x, _, sp = self.run_site(site, (cap, 0), {19: OBJ}, bytes(mem))
                    self.assertEqual(x[8], want, f'{site:#x}: {count} repetitions, cap {cap}')
                    self.assertEqual(x[19], OBJ); self.assertEqual(sp, STACK + 0x8000)

    def test_postfx_gates(self):
        # (site, the object register and its value, the field, the register the load fills, the bit)
        for site, word, r, bit, save, _ in patch.postfx_gates:
            base_reg = (word >> 5) & 31
            field = 0x1110 if site == 0xd7eec else 0x500
            for mask in (0, 1, 2, 3, 0xc):
                for value in (0, 1):
                    mem = bytearray(0x2000); mem[field] = value
                    regs = {base_reg: OBJ}
                    if site == 0xd7eec: regs[8] = 0x1110   # ldrb w8,[x0,x8]: the offset in x8
                    x, nzcv, sp = self.run_site(site, (0, mask), regs, bytes(mem))
                    want = 0 if mask >> bit & 1 else value
                    self.assertEqual(x[r], want, f'{site:#x}: field {value}, DM_TOTK_POSTFX={mask}')
                    self.assertEqual(nzcv, 0x60000000, f'{site:#x}: the flags are kept')
                    self.assertEqual(sp, STACK + 0x8000)
                    if save: self.assertEqual((x[16], x[17]), (0x1111 * 17, 0x1111 * 18), f'{site:#x}: x16 / x17 restored')


if __name__ == '__main__':
    unittest.main()
