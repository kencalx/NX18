"""Ocarina of Time v131072 crowd simulation throttlers (dm/games/0400486024DEC000/patches.py crowd_throttlers):
DM_OOT_CROWD (state page +0x2c0, decimal 0 or 1..63, default 55 with dist_reg or 23 without; 0 = as shipped) exposes OOT's built-in Owl LODMgr and
LocalDepthShadowParam crowd throttlers across seven verified sites:
  - 0x3b565f8 (bit 0 = 30 Hz interval 2, bit 3 = 20 Hz interval 3, bit 5 = 30 Hz AreaNear > 10 m): CalcSkip interval
  - 0x3b56a34, 0x369d74 (bit 1): Havok Cloth ClothSkipNearest cap (max 1 nearest slot for crowd; Link/protected untouched)
  - 0xb0fa0, 0xb1218 (bit 2): LocalDepthShadowParam::IsHideShadowOnCalcSkip = 1 (fades off-camera CalcSkipped shadows)
  - 0xaf51c, 0xafa78 (bit 4): extends CalcSkip shadow fade to distant on-screen areas (mArea in 1..3; Near/Mid0 kept)

Verifies every ctx.site context word against stock_main.elf when available, checks BINDING / ctx.env / no-state-page
behavior, and executes every stub on real ARM64 via Unicorn 2.1.4 asserting x0..x30, v0..v31, NZCV, and sp."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import struct
import sys
import types
import unittest

DM_DIR = Path(__file__).resolve().parents[2]
TOOLS_DIR = DM_DIR / 'tools'
if not (TOOLS_DIR / 'nso_asm.py').exists():
    for anc in Path(__file__).resolve().parents:
        alt_tools = anc / 'nx18-x3-preview/dm/tools'
        if (alt_tools / 'nso_asm.py').exists():
            TOOLS_DIR = alt_tools
            break
sys.path.insert(0, str(TOOLS_DIR))
from nso_asm import B   # noqa: E402
import docs_patches     # noqa: E402

try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = None
    arm = None

spec = importlib.util.spec_from_file_location('oot_patches', DM_DIR / 'games/0400486024DEC000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(patch)

BASE = 0x10000000
AREA = 0x3c40000
STATE = 0x3d00000
OBJ_A = 0x40000000   # primary object (param / bucket / shadow param / LODComponent)
OBJ_B = 0x40010000   # secondary object (LODComponent when primary is ClothSkipNearest bucket)
STACK = 0x40100000
TEXT_FILE_BIAS = 0x1000   # PT_LOAD[0] .text VA 0x0 -> file offset 0x1000 in stock_main.elf

ALL_SITES = (
    0x3b565f8,
    0x3b56a34,
    0x369d74,
    0xb0fa0,
    0xb1218,
    0xaf51c,
    0xafa78,
)

# Register IDs for x0..x30 and q0..q31 in unicorn.arm64_const
X_REGS = (
    tuple(getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)) + (arm.UC_ARM64_REG_FP, arm.UC_ARM64_REG_LR)
    if arm is not None else ()
)
Q_REGS = tuple(getattr(arm, f'UC_ARM64_REG_Q{i}') for i in range(32)) if arm is not None else ()


def find_stock_elf():
    env_p = os.environ.get('OOT_STOCK_MAIN_ELF')
    if env_p and Path(env_p).is_file():
        return Path(env_p)
    for anc in Path(__file__).resolve().parents:
        cand = anc / 'work/oot/stock_main.elf'
        if cand.is_file():
            return cand
        cand2 = anc / 'oot/stock_main.elf'
        if cand2.is_file():
            return cand2
    return None


def build(state: int | None = STATE):
    """Run crowd_throttlers against a recording context: (words, puts, sites, env_rows, stdout)."""
    words, puts, sites, env_rows = [], {}, {}, []
    ctx = types.SimpleNamespace(
        here=lambda: AREA + 4 * len(words),
        emit=words.append,
        site=sites.__setitem__,
        put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
        state=state,
        env=lambda *a: env_rows.append(a),
    )
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        patch.crowd_throttlers(ctx)
    return words, puts, sites, env_rows, buf.getvalue()


class Layout(unittest.TestCase):
    def test_sites_env_branches_and_orig_words(self):
        words, puts, sites, env_rows, out = build()
        self.assertEqual(out, '')
        self.assertEqual(env_rows, [('DM_OOT_CROWD', 0x2c0, 55, 1, 63)])
        self.assertEqual(set(puts), set(ALL_SITES))
        # Ensure non-overlapping state offset relative to existing OOT stubs (+0x2a0, +0x2b0, +0x2b4).
        used = {patch.nowait_state} | {v[2] for v in patch.ratio_carry.values()}
        self.assertNotIn(patch.crowd_state, used)

        # Every site must have multiple surrounding context words asserted (6 or 7 each -> 45 total).
        self.assertGreaterEqual(len(sites), 45)
        for site in ALL_SITES:
            self.assertIn(site, sites)
            ws, why = puts[site]
            self.assertEqual(len(ws), 1)
            self.assertEqual(ws[0] & 0xfc000000, 0x14000000, f'{site:#x}: unconditional B to stub')
            d = ws[0] & 0x3ffffff
            d -= (d & 0x2000000) << 1
            start = site + 4 * d
            self.assertGreaterEqual(start, AREA)
            i = (start - AREA) // 4
            self.assertEqual(struct.pack('<I', words[i]).hex(), sites[site], f'{site:#x}: stub starts with exact original word')
            self.assertTrue(any(words[j] == B(AREA + 4 * j, site + 4) for j in range(i, min(i + 28, len(words)))),
                            f'{site:#x}: stub branches back to site + 4')
            self.assertIn('0 = as shipped', why)

    def test_no_state_page_skips_gracefully_with_red_message(self):
        for bad_state in (0, None):
            words, puts, sites, env_rows, out = build(state=bad_state)
            self.assertEqual(words, [])
            self.assertEqual(puts, {})
            self.assertEqual(sites, {})
            self.assertEqual(env_rows, [])
            self.assertIn('[RED]', out)
            self.assertIn('DM_OOT_CROWD', out)

    def test_binding_entries_pass_docs_patches_schema(self):
        self.assertTrue(patch.BINDING)
        for entry in patch.BINDING:
            self.assertIsNone(docs_patches.binding_error(entry, own=True), f'invalid BINDING entry: {entry!r}')
        self.assertTrue(any('DM_OOT_CROWD' in e['what'] for e in patch.BINDING))

    def test_v131072_stubs_wires_crowd_throttlers(self):
        words, puts, sites, env_rows = [], {}, {}, []
        ctx = types.SimpleNamespace(
            here=lambda: AREA + 4 * len(words),
            emit=words.append,
            site=sites.__setitem__,
            put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
            state=STATE,
            env=lambda *a: env_rows.append(a),
        )
        patch.STUBS['e0f3ccfaf50065ae4ea01eb5aeb13b1a'](ctx)
        for site in ALL_SITES:
            self.assertIn(site, puts)
        self.assertIn(('DM_OOT_CROWD', 0x2c0, 55, 1, 63), env_rows)
        self.assertIn(('DM_OOT_PRESENT_NOWAIT', 0x2a0, 0, 1, 1), env_rows)

    def test_every_asserted_site_word_matches_stock_main_elf(self):
        elf_path = find_stock_elf()
        self.assertIsNotNone(elf_path, 'stock_main.elf not found for binary byte verification')
        assert elf_path is not None
        _, _, sites, _, _ = build()
        with open(elf_path, 'rb') as f:
            for va, want_hex in sorted(sites.items()):
                f.seek(va + TEXT_FILE_BIAS)
                got = f.read(4)
                self.assertEqual(got.hex(), want_hex, f'stock_main.elf mismatch at VA {va:#x}: got {got.hex()}, want {want_hex}')


@unittest.skipIf(uc is None, 'unicorn not installed')
class RunARM64(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.words, cls.puts, cls.sites, _, _ = build()

    def run_site(self, site, crowd_val, regs, mem_a=b'', mem_b=b''):
        """Execute stub at `site` from site -> site + 4 on real ARM64 via Unicorn.
        Returns (x_after[0..30], q_after[0..31], nzcv_after, sp_after, x_init[0..30], q_init[0..31])."""
        assert uc is not None and arm is not None
        u = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        site_page = BASE + (site & ~0xfff)
        regions = (
            (site_page, 0x2000),
            (BASE + AREA, 0x10000),
            (BASE + STATE, 0x1000),
            (OBJ_A, 0x2000),
            (OBJ_B, 0x2000),
            (STACK, 0x10000),
        )
        mapped = set()
        for addr, size in regions:
            if addr not in mapped:
                u.mem_map(addr, size)
                mapped.add(addr)

        u.mem_write(BASE + AREA, struct.pack(f'<{len(self.words)}I', *self.words))
        ws, _ = self.puts[site]
        u.mem_write(BASE + site, struct.pack('<I', ws[0]))
        u.mem_write(BASE + STATE + patch.crowd_state, struct.pack('<I', crowd_val))
        u.mem_write(OBJ_A, mem_a or bytes(0x2000))
        u.mem_write(OBJ_B, mem_b or bytes(0x2000))

        x_init = [regs.get(r, 0x1111000000000000 | (0x101 * (r + 1))) for r in range(31)]
        for r, val in enumerate(x_init):
            u.reg_write(X_REGS[r], val)

        # Distinct 128-bit sentinel per SIMD register v0..v31.
        q_init = [((0xA500000000000000 + i) << 64) | (0x5A00000000000000 + i) for i in range(32)]
        for i, val in enumerate(q_init):
            u.reg_write(Q_REGS[i], val)

        init_sp = STACK + 0x8000
        init_nzcv = 0x60000000   # Z=1, C=1, N=0, V=0
        u.reg_write(arm.UC_ARM64_REG_SP, init_sp)
        u.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

        u.emu_start(BASE + site, BASE + site + 4, count=64)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_PC), BASE + site + 4, f'{site:#x}: did not return to site + 4')

        x_after = [u.reg_read(X_REGS[r]) for r in range(31)]
        q_after = [u.reg_read(Q_REGS[i]) for i in range(32)]
        nzcv_after = u.reg_read(arm.UC_ARM64_REG_NZCV)
        sp_after = u.reg_read(arm.UC_ARM64_REG_SP)
        return x_after, q_after, nzcv_after, sp_after, x_init, q_init

    def assert_preserved(self, site, dest_reg, x_after, q_after, nzcv_after, sp_after, x_init, q_init, expect_nzcv_kept):
        self.assertEqual(sp_after, STACK + 0x8000, f'{site:#x}: sp modified')
        for r in range(31):
            if r == dest_reg:
                continue
            self.assertEqual(x_after[r], x_init[r], f'{site:#x}: GPR x{r} clobbered')
        for i in range(32):
            self.assertEqual(q_after[i], q_init[i], f'{site:#x}: SIMD v{i} clobbered')
        if expect_nzcv_kept:
            self.assertEqual(nzcv_after, 0x60000000, f'{site:#x}: NZCV clobbered when control bit clear')

    def test_calcskip_interval_stub(self):
        site = 0x3b565f8
        dist_close = struct.unpack('<I', struct.pack('<f', 25.0))[0]
        dist_far = struct.unpack('<I', struct.pack('<f', 400.0))[0]
        for stock_iv in (0, 1, 2, 3, 4):
            mem = bytearray(0x2000)
            struct.pack_into('<I', mem, 0, stock_iv)
            for zone_w21 in (0, 1, 2, 3, 5, 6):
                for dist_bits, is_far in ((dist_close, False), (dist_far, True)):
                    for crowd_val in (0, 1, 2, 4, 6, 7, 8, 9, 16, 23, 31, 32, 39, 55, 63):
                        x, q, nzcv, sp, xi, qi = self.run_site(
                            site, crowd_val, {0: OBJ_A, 20: dist_bits, 21: zone_w21}, bytes(mem)
                        )
                        active = bool(crowd_val & 0x29)
                        if not active or zone_w21 == 0:
                            want = stock_iv
                        elif zone_w21 == 1:
                            want = max(stock_iv, 2) if ((crowd_val & 0x20) and is_far) else stock_iv
                        else:
                            if crowd_val & 0x8:
                                want = max(stock_iv, 3)
                            elif crowd_val & 0x1:
                                want = max(stock_iv, 2)
                            else:
                                want = stock_iv
                        self.assertEqual(x[8], want, f'site {site:#x}: stock={stock_iv} w21={zone_w21} far={is_far} crowd={crowd_val}')
                        self.assert_preserved(site, 8, x, q, nzcv, sp, xi, qi, expect_nzcv_kept=not active)

    def test_clothskip_nearest_cap_stubs_and_link_protection(self):
        # (site, lod_reg)
        for site, lod_reg in ((0x3b56a34, 25), (0x369d74, 21)):
            # (label, mStateFlags, should_clamp_when_bit1_set)
            actor_cases = (
                ('crowd_npc', 0x80, True),
                ('crowd_npc_with_cloth', 0x80 | (1 << 22) | (1 << 12), True),
                ('link_no_enable_calcskip', 0x0 | (1 << 22), False),
                ('link_clothskip_disable_bit38', 0x80 | (1 << 38), False),
                ('protected_bit37', 0x80 | (1 << 37), False),
                ('event_disable_bit0', 0x80 | 0x1, False),
                ('cutscene_disable_bit9', 0x80 | 0x200, False),
            )
            for label, state_flags, should_clamp in actor_cases:
                mem_lod = bytearray(0x2000)
                struct.pack_into('<Q', mem_lod, 0xb8, state_flags)
                for stock_count in (0, 1, 2, 4, 6):
                    mem_bucket = bytearray(0x2000)
                    struct.pack_into('<I', mem_bucket, 0x178, stock_count)
                    for crowd_val in (0, 1, 2, 4, 7, 15, 23, 31):
                        x, q, nzcv, sp, xi, qi = self.run_site(
                            site, crowd_val, {9: OBJ_A, lod_reg: OBJ_B}, bytes(mem_bucket), bytes(mem_lod)
                        )
                        bit1 = bool(crowd_val & 0x2)
                        want = min(stock_count, 1) if (bit1 and should_clamp) else stock_count
                        self.assertEqual(x[10], want,
                                         f'site {site:#x} ({label}): count={stock_count} crowd={crowd_val}')
                        self.assert_preserved(site, 10, x, q, nzcv, sp, xi, qi, expect_nzcv_kept=not bit1)

    def test_hide_shadow_on_calcskip_stubs(self):
        for site in (0xb0fa0, 0xb1218):
            for stock_val in (0, 1):
                mem = bytearray(0x2000)
                mem[0x8f] = stock_val
                for crowd_val in (0, 1, 2, 3, 4, 7, 16, 23, 31):
                    x, q, nzcv, sp, xi, qi = self.run_site(site, crowd_val, {20: OBJ_A}, bytes(mem))
                    bit2 = bool(crowd_val & 0x4)
                    want = 1 if bit2 else stock_val
                    self.assertEqual(x[8], want, f'site {site:#x}: stock={stock_val} crowd={crowd_val}')
                    # Neither branch touches NZCV at all.
                    self.assert_preserved(site, 8, x, q, nzcv, sp, xi, qi, expect_nzcv_kept=True)

    def test_shadow_far_onscreen_viewstate_stubs(self):
        for site in (0xaf51c, 0xafa78):
            for area in (0, 1, 2, 3, 4, 5):
                for view_state in (1, 2, 3):
                    mem = bytearray(0x2000)
                    mem[0xb4] = area
                    mem[0xb5] = view_state
                    for crowd_val in (0, 4, 7, 16, 20, 23, 31):
                        x, q, nzcv, sp, xi, qi = self.run_site(site, crowd_val, {21: OBJ_A}, bytes(mem))
                        bit4 = bool(crowd_val & 0x10)
                        want = 1 if (bit4 and 1 <= area <= 3) else view_state
                        self.assertEqual(x[8], want,
                                         f'site {site:#x}: area={area} view={view_state} crowd={crowd_val}')
                        self.assert_preserved(site, 8, x, q, nzcv, sp, xi, qi, expect_nzcv_kept=not bit4)


if __name__ == '__main__':
    unittest.main()
