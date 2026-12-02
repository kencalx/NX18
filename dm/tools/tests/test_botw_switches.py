"""Breath of the Wild 1.9.0's own switches (dm/games/01007EF00011E000/patches.py; NX18-X2.0 zelda-ghidra-2026-11-28.md): each stub reads a u32 the loader writes at
state +0x300.. from its DM_BOTW_* variable (ctx.env, patch_nso.py ENV rows, loader.c state_env_apply). The layout and the declared switches are checked without game
files; with unicorn (optional) each stub runs on ARM64."""
import importlib.util
from pathlib import Path
import struct
import sys
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import B, BL   # noqa: E402
try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]   (optional: the runs are skipped without it)
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = arm = None

spec = importlib.util.spec_from_file_location('botw_patches', Path(__file__).resolve().parents[2] / 'games/01007EF00011E000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

BASE, AREA, STATE, OBJ = 0x10000000, 0x2000000, 0x2100000, 0x40000000
RET = 0xd65f03c0
needs_unicorn = unittest.skipIf(uc is None, 'optional ARM64 execution dependency: unicorn')


def build(env=True):
    """Run frame_step against a recording context: (words at AREA, {site: (words, why)}, {site: original hex}, {switch: (offset, default, lo, hi)})."""
    words, puts, sites, envs = [], {}, {}, {}
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__,
                                put=lambda off, ws, why: puts.__setitem__(off, (ws, why)), state=STATE, render_scale=0, step_max=0, capabilities=set(), address=lambda off: 0)
    if env: ctx.env = lambda name, off, default, lo, hi: envs.__setitem__(name, (off, default, lo, hi))
    patch.frame_step(ctx)
    return words, puts, sites, envs


def target(site, w):
    """where the b / bl at site goes"""
    return site + (((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4


class Switches(unittest.TestCase):
    def test_words_apart(self):
        _, _, _, envs = build()
        offs = [o for o, *_ in envs.values()] + [o for o in (0x304, 0x308) if 'DM_BOTW_YIELD_EVERY' in envs]
        self.assertEqual(len(offs), len(set(offs)), 'no two words share a state offset')
        self.assertTrue(all(0x300 <= o < 0x320 for o in offs), 'past the screen-shape fields and the fov ring (+0x100..+0x1ff)')

    def test_a_dry_run_without_env_still_builds(self):   # docs_patches.py's context has no env
        self.assertEqual(build(env=False)[1].keys(), build()[1].keys())


class Machine(unittest.TestCase):
    """the stubs and the sites they replace, in an ARM64 emulator, with the defaults the loader writes when the page is installed"""
    def setUp(self):
        assert uc is not None and arm is not None
        words, puts, _, envs = build()
        self.u = u = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        for a, n in ((BASE, AREA), (BASE + AREA, 0x10000), (BASE + STATE, 0x4000), (OBJ, 0x2000)):
            u.mem_map(a, n)
        u.reg_write(arm.UC_ARM64_REG_CPACR_EL1, 3 << 20)
        u.mem_write(BASE + AREA, struct.pack(f'<{len(words)}I', *words))
        for off, (ws, _) in puts.items(): u.mem_write(BASE + off, struct.pack(f'<{len(ws)}I', *ws))
        for off, d, _, _ in envs.values(): self.put(off, d)

    def put(self, off, v): self.u.mem_write(BASE + STATE + off, struct.pack('<I', v))

    def until(self, start, stops, setup=lambda u: None):   # run from start to the first of stops; which one it reached
        assert uc is not None and arm is not None
        u, hit = self.u, []
        u.reg_write(arm.UC_ARM64_REG_SP, OBJ + 0x1800); setup(u)
        h = u.hook_add(uc.UC_HOOK_CODE, lambda uu, a, s, d: (hit.append(a), uu.emu_stop()) if a in stops else None)
        u.emu_start(BASE + start, BASE + 0x7fffffc, count=40)
        u.hook_del(h)
        self.assertTrue(hit, 'the stub reached none of its ends')
        return hit[0]

    def reg_after(self, site, setup, reg):   # run a stub from its site back to the site's next instruction; a register then
        assert uc is not None and arm is not None
        self.assertEqual(self.until(site, (BASE + site + 4,), setup), BASE + site + 4)
        return self.u.reg_read(reg)


# E2: DM_BOTW_YIELD_EVERY
YIELD_SITES, WRAP = {0x1540e54: 0x304, 0xb39f9c: 0x308}, 0xeb0380


class YieldLayout(unittest.TestCase):
    def test_declared(self):
        self.assertEqual(build()[3]['DM_BOTW_YIELD_EVERY'], (0x300, 32, 1, 4096))

    def test_sites(self):
        words, puts, sites, _ = build()
        self.assertEqual(sites[WRAP], 'a8c11b14')
        for site in YIELD_SITES:
            self.assertEqual(sites[site], struct.pack('<I', BL(site, WRAP)).hex(), 'the shipped bl to the YieldThread wrapper')
            (w,), why = puts[site]
            self.assertEqual(w & 0xfc000000, 0x94000000, 'still a bl: the stub returns or tail-calls the wrapper')
            self.assertIn('DM_BOTW_YIELD_EVERY', why)
            i = (target(site, w) - AREA) // 4   # every path that does not ret ends in the wrapper
            self.assertEqual(words[i + 10], B(AREA + 4 * (i + 10), WRAP))
            self.assertEqual(words[i:i + 11].count(RET), 1, 'one ret: the countdown path')


@needs_unicorn
class YieldRun(Machine):
    def call(self, site):   # 'yield' when the stub reached the wrapper, 'skip' when it returned to the site's next instruction
        assert arm is not None
        u = self.u; back = BASE + site + 4
        u.reg_write(arm.UC_ARM64_REG_X30, 0)
        got = self.until(site, (BASE + WRAP, back))
        if got == BASE + WRAP: self.assertEqual(u.reg_read(arm.UC_ARM64_REG_X30), back, 'the wrapper returns to the site\'s next instruction')
        return 'yield' if got == BASE + WRAP else 'skip'

    def test_one_yield_in_n(self):
        for n, want in ((32, 32), (1, 1), (0, 1), (4, 4)):
            for site, left in YIELD_SITES.items():
                self.put(0x300, n); self.put(left, 0)
                got = [self.call(site) for _ in range(3 * want)]
                self.assertEqual(got.count('yield'), 3, f'N={n}')
                self.assertTrue(all(got[i] == 'yield' for i in range(0, 3 * want, want)), 'the first call yields, then one in N')

    def test_two_sites_count_on_their_own(self):
        self.put(0x300, 3); self.put(0x304, 0); self.put(0x308, 0)
        self.assertEqual([self.call(0x1540e54) for _ in range(2)], ['yield', 'skip'])
        self.assertEqual(self.call(0xb39f9c), 'yield')


# E7: DM_BOTW_CUBE_RATE
CUBE = 0xfbe5a0


class CubeLayout(unittest.TestCase):
    def test_declared(self):
        _, puts, sites, envs = build()
        self.assertEqual(envs['DM_BOTW_CUBE_RATE'], (0x30c, 0, 1, 1), 'off by default')
        self.assertEqual(sites[CUBE], 'fd7bbca9')
        self.assertEqual(puts[CUBE][0][0] & 0xfc000000, 0x14000000, 'a plain b at the entry')


@needs_unicorn
class CubeRun(Machine):
    def cube(self, rate=1, fps=60.0, own=0, step=1, frame=1):
        assert arm is not None
        a = arm
        self.put(0x30c, rate); self.u.mem_write(BASE + STATE, struct.pack('<f', fps)); self.put(0x24, own); self.put(0x20, step); self.put(0x30, frame)
        got = self.until(CUBE, (BASE + CUBE + 4, OBJ), lambda u: u.reg_write(a.UC_ARM64_REG_X30, OBJ))   # a return to OBJ is the skip
        if got == BASE + CUBE + 4: self.assertEqual(self.u.reg_read(arm.UC_ARM64_REG_SP), OBJ + 0x1800 - 0x40, 'the shipped first instruction ran')
        return 'run' if got == BASE + CUBE + 4 else 'skip'

    def test_parity(self):
        self.assertEqual([self.cube(frame=f) for f in range(4)], ['run', 'skip', 'run', 'skip'])
        self.assertEqual(self.cube(rate=0), 'run', 'DM_BOTW_CUBE_RATE=0 (the default): every frame')
        self.assertEqual(self.cube(fps=0.0), 'run', 'no target fps: the game\'s own interval')
        self.assertEqual(self.cube(step=2), 'run', 'a two-vsync step: the Switch\'s rate already')
        self.assertEqual(self.cube(step=0), 'run', 'no step decided yet')
        self.assertEqual(self.cube(own=1), 'run', 'the game fixes its own step')


# E8: DM_BOTW_ZPREPASS
ZPRE = (0xfe675c, 0xfe67b0)


class ZprepassLayout(unittest.TestCase):
    def test_declared(self):
        _, _, sites, envs = build()
        self.assertEqual(envs['DM_BOTW_ZPREPASS'], (0x310, 1, 1, 1), 'the game\'s own pre-pass by default')
        for s in ZPRE: self.assertEqual(sites[s], '08215739')


@needs_unicorn
class ZprepassRun(Machine):
    def test_config_byte(self):
        assert arm is not None
        a = arm
        def cfg(u): u.reg_write(a.UC_ARM64_REG_X8, OBJ); u.mem_write(OBJ + 0x5c8, b'\x01')
        for site in ZPRE:
            self.put(0x310, 1); self.assertEqual(self.reg_after(site, cfg, arm.UC_ARM64_REG_W8), 1, 'the default: the game\'s own')
            self.put(0x310, 0); self.assertEqual(self.reg_after(site, cfg, arm.UC_ARM64_REG_W8), 0, 'DM_BOTW_ZPREPASS=0')


# P3: DM_BOTW_SHADOW
SHADOW = 0x124ef04


class ShadowLayout(unittest.TestCase):
    def test_declared(self):
        _, _, sites, envs = build()
        self.assertEqual(envs['DM_BOTW_SHADOW'], (0x314, 0, 480, 896))
        self.assertEqual(sites[SHADOW], '0870e0f2')


@needs_unicorn
class ShadowRun(Machine):
    def test_level3(self):
        assert arm is not None
        a, low = arm, 0x02d002d001e0
        def x8(u): u.reg_write(a.UC_ARM64_REG_X8, low)
        self.assertEqual(self.reg_after(SHADOW, x8, arm.UC_ARM64_REG_X8), 896 << 48 | low, 'the default: 896')
        self.put(0x314, 720)
        self.assertEqual(self.reg_after(SHADOW, x8, arm.UC_ARM64_REG_X8), 720 << 48 | low, 'DM_BOTW_SHADOW=720: levels 480, 720, 720, 720')


# P6: DM_BOTW_TEX_LODBIAS
LOD = (0x12fa0, 0xecc2f4)


class LodbiasLayout(unittest.TestCase):
    def test_declared(self):
        _, _, sites, envs = build()
        self.assertEqual(envs['DM_BOTW_TEX_LODBIAS'], (0x318, 0, 1, 1))
        self.assertEqual((sites[LOD[0]], sites[LOD[1]]), ('801240bd', '601241bd'))


@needs_unicorn
class LodbiasRun(Machine):
    def test_bias(self):
        assert arm is not None
        a = arm
        def obj(u):
            u.reg_write(a.UC_ARM64_REG_X20, OBJ); u.reg_write(a.UC_ARM64_REG_X19, OBJ)
            u.mem_write(OBJ + 0x10, struct.pack('<f', -0.25)); u.mem_write(OBJ + 0x110, struct.pack('<f', -0.25))
            u.reg_write(a.UC_ARM64_REG_NZCV, 0x60000000)
        f = lambda v: struct.unpack('<f', struct.pack('<I', v & 0xffffffff))[0]
        for site in LOD:
            self.put(0x318, 0); self.assertEqual(f(self.reg_after(site, obj, arm.UC_ARM64_REG_S0)), -0.25, 'the default: the game\'s bias')
            self.put(0x318, 1); self.assertEqual(f(self.reg_after(site, obj, arm.UC_ARM64_REG_S0)), 0.5)
            self.assertEqual(self.u.reg_read(arm.UC_ARM64_REG_NZCV) & 0xf0000000, 0x60000000, 'flags untouched')


if __name__ == '__main__':
    unittest.main()
