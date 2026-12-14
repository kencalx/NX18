"""Wave 18 tests: Switch 2 fleet rollout, upscaler_rcas / DM_OOT_CROWD presets,
generic structural Phive/Owl crowd stub emitter (phive_crowd.emit_crowd_throttlers),
and player_env.h kept switch coverage.

Covers:
  1. Generated game.py header macros for all 10 Switch 2 flagship profiles.
  2. Launcher JSON schema conformance (docs/launcher.schema.json) for OOT, MKW,
     Star Fox, Bananza, and Wonder S2 (including preset_env and no added UI rows).
  3. End-to-end phive_crowd.emit_crowd_throttlers ARM64 assembly + Unicorn execution
     across 0 / 55 / 63, Link protection, and dist=None fallback (skipped cleanly
     if optional Unicorn is unavailable).
  4. player_env.h presence of all 5 new kept switches and docs/env_switches.tsv rows.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import types
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
TOOLS_DIR = REPO / 'dm/tools'
TESTS_DIR = Path(__file__).resolve().parent
GAMES_DIR = REPO / 'dm/games'
sys.path.insert(0, str(TOOLS_DIR))
sys.path.insert(0, str(TESTS_DIR))
sys.path.insert(0, str(GAMES_DIR))

from nso_asm import B  # noqa: E402
import phive_crowd  # noqa: E402
import test_launcher_settings as tls  # noqa: E402
import test_w13_phive_havok_match as w13_phive  # noqa: E402

try:
    import unicorn as uc  # pyright: ignore[reportMissingImports]
    from unicorn import arm64_const as arm  # pyright: ignore[reportMissingImports]
except ImportError:
    uc = None
    arm = None

_oot_spec = importlib.util.spec_from_file_location('oot_patches_w18', GAMES_DIR / '0400486024DEC000/patches.py')
assert _oot_spec is not None and _oot_spec.loader is not None
oot_patch = importlib.util.module_from_spec(_oot_spec)
_oot_spec.loader.exec_module(oot_patch)

GAME_PY = GAMES_DIR / 'game.py'
BASE = 0x10000000
AREA = 0x3C40000
STATE = 0x3D00000
OBJ_A = 0x40000000
OBJ_B = 0x40010000
STACK = 0x40100000

# (gid, replay_rt, frame_wg, upload_slots, upscaler_rcas, upscaler_bilinear)
SWITCH2_FLAGSHIPS = (
    ('0400486024DEC000', 1, 1, 16, 1, 0),  # Ocarina of Time
    ('040015100B514001', 1, 1, 3, 0, 0),  # Super Mario Bros. Wonder S2
    ('0400380020056000', 1, 1, 8, 0, 0),  # Splatoon Raiders
    ('040041E0212AE000', 1, 1, 8, 0, 0),  # Fast Fusion
    ('040074A01BF12000', 1, 1, 8, 0, 1),  # Donkey Kong Bananza
    ('040077201BE50000', 1, 1, 8, 0, 0),  # Kirby Air Riders
    ('04007EF01F8AE000', 1, 1, 8, 0, 0),  # Fire Emblem Fortune's Weave
    ('0400C3F00006E000', 1, 1, 8, 1, 0),  # Mario Kart World
    ('0400E88025B1A000', 1, 1, 8, 1, 0),  # Star Fox
    ('0400F2C0115B6001', 1, 1, 8, 0, 0),  # Tears of the Kingdom S2
)

NEW_KEPT_SWITCHES = (
    'DM_NVN_UP_RCAS',
    'DM_NVN_POOL_REQ_MB',
    'DM_NVN_POOL_REQ_MS',
    'DM_YIELD_WFET',
    'DM_QOS_UI_CAP',
)


def _ldr32_imm(rt: int, rn: int, off: int) -> int:
    return 0xB9400000 | ((off // 4) << 10) | (rn << 5) | rt


def _movz_w(rd: int, imm: int) -> int:
    return 0x52800000 | ((imm & 0xFFFF) << 5) | rd


def _cmp_w_imm(rn: int, imm: int) -> int:
    return 0x7100001F | ((imm & 0xFFF) << 10) | (rn << 5)


def _b_cond(cond: int, pc: int, tgt: int) -> int:
    return 0x54000000 | ((((tgt - pc) >> 2) & 0x7FFFF) << 5) | cond


def _f32_bits(val: float) -> int:
    return struct.unpack('<I', struct.pack('<f', val))[0]


def _make_ctx(state: int | None = STATE):
    words: list[int] = []
    puts: dict[int, tuple[list[int], str]] = {}
    sites: dict[int, str] = {}
    env_rows: list[tuple] = []
    ctx = types.SimpleNamespace(
        here=lambda: AREA + 4 * len(words),
        emit=words.append,
        site=sites.__setitem__,
        put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
        state=state,
        env=lambda *a: env_rows.append(a),
    )
    return ctx, words, puts, sites, env_rows


class Switch2FleetHeaderMacros(unittest.TestCase):
    def test_generated_headers_for_all_10_flagships(self):
        env = {k: v for k, v in os.environ.items() if k != 'DM_GAMES_DIR'}
        with tempfile.TemporaryDirectory() as tmp:
            for gid, rrt, fwg, upsl, urc, ubl in SWITCH2_FLAGSHIPS:
                with self.subTest(gid=gid):
                    out = Path(tmp) / f'{gid}.h'
                    subprocess.run(
                        [sys.executable, '-B', str(GAME_PY), 'header', gid, str(out)],
                        env=env,
                        check=True,
                        capture_output=True,
                        text=True,
                    )
                    text = out.read_text(encoding='utf-8')
                    self.assertIn(f'#define DM_GAME_REPLAY_RT {rrt}', text)
                    self.assertIn(f'#define DM_GAME_FRAME_WG {fwg}', text)
                    self.assertIn(f'#define DM_GAME_UPLOAD_SLOTS {upsl}', text)
                    self.assertIn(f'#define DM_GAME_UP_RCAS {urc}', text)
                    self.assertIn(f'#define DM_GAME_UP_BILINEAR {ubl}', text)


class FleetLauncherSchemaConformance(unittest.TestCase):
    def _build_launcher(self, gid: str, fixups: tuple[str, ...] = ()):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(tls.settings.nacp, 'languages', return_value=['en-US']), \
                patch.dict(os.environ, {'GFXAPI': 'nvn'}):
            os.environ.pop('SETTINGS_PLATFORM', None)
            if fixups:
                (Path(tmp) / 'main.fixups.tsv').write_text(
                    ''.join(f'# {k}\t1\n' for k in fixups), encoding='utf-8'
                )
            return tls.settings.build(gid, tmp, Path(tmp) / 'control.nacp')

    def test_flagship_launcher_json_conforms_to_schema(self):
        schema = json.loads((REPO / 'docs/launcher.schema.json').read_text(encoding='utf-8'))
        cases = (
            ('0400486024DEC000', ('DYNAMIC_RESOLUTION',)),
            ('0400C3F00006E000', ()),
            ('0400E88025B1A000', ()),
            ('040074A01BF12000', ()),
            ('040015100B514001', ()),
        )
        built = {}
        for gid, fixups in cases:
            with self.subTest(gid=gid):
                doc = self._build_launcher(gid, fixups)
                self.assertEqual(tls.conforms(doc, schema, schema), [], gid)
                envs = {r['env'] for r in doc['settings']}
                self.assertNotIn('DM_NVN_UP_RCAS', envs)
                self.assertNotIn('DM_OOT_CROWD', envs)
                built[gid] = doc

        self.assertEqual(
            built['0400486024DEC000']['preset_env'],
            {
                'battery': {'DM_DRS_LOWEST': '1', 'DM_OOT_CROWD': '63'},
                'quality': {
                    'DM_NVN_CUBE_ALT': '0',
                    'DM_NVN_LOSSY': '0',
                    'DM_NVN_UP_RCAS': '0',
                    'DM_OOT_CROWD': '0',
                },
            },
        )
        self.assertEqual(built['0400C3F00006E000']['preset_env']['quality']['DM_NVN_UP_RCAS'], '0')
        self.assertEqual(built['0400E88025B1A000']['preset_env']['quality']['DM_NVN_UP_RCAS'], '0')
        # Bananza keeps its exact existing preset_env (upscaler_bilinear, not upscaler_rcas)
        self.assertEqual(
            built['040074A01BF12000']['preset_env'],
            {
                'battery': {
                    'DM_FPS_CTL': 'hold30',
                    'DM_DRS_LOWEST': '1',
                    'DM_BNZ_NDSR_RATE': '1',
                    'DM_BNZ_CUBE_INTERVAL': '16',
                },
                'quality': {
                    'DM_NVN_PASS_ALT': '0',
                    'DM_NVN_CUBE_ALT': '0',
                    'DM_NVN_UP_BILINEAR': '0',
                    'DM_DRS_GPU_SCALE': '0',
                    'DM_NVN_LOSSY': '0',
                },
            },
        )
        self.assertNotIn('DM_NVN_UP_RCAS', built['040015100B514001'].get('preset_env', {}).get('quality', {}))


class PhiveCrowdGenericEmitter(unittest.TestCase):
    def _build_synthetic_with_dist(self):
        img0, te0, ro0, data0, _ = w13_phive.build_synthetic_owl_image()
        img1 = bytearray(img0)
        struct.pack_into('<I', img1, 0x3FFC, _ldr32_imm(23, 24, 0x94))
        struct.pack_into('<I', img1, 0x401C, _cmp_w_imm(9, 5))
        struct.pack_into('<I', img1, 0x4020, _b_cond(0x0, 0x4020, 0x4180))
        struct.pack_into('<II', img1, 0x4180, _movz_w(22, 1), B(0x4184, 0x402C))
        res_nodist, why0 = phive_crowd.find_crowd_sites(bytes(img0), te0, ro0, data0)
        res_dist, why1 = phive_crowd.find_crowd_sites(bytes(img1), te0, ro0, data0)
        self.assertIsNotNone(res_nodist, why0)
        self.assertIsNotNone(res_dist, why1)
        return res_nodist, res_dist

    def _run_site(self, words, puts, site, crowd_val, regs, mem_a=b'', mem_b=b'', state_off=0x2C0):
        if uc is None or arm is None:
            self.skipTest('unicorn not installed')
        assert uc is not None and arm is not None
        x_regs = tuple(getattr(arm, f'UC_ARM64_REG_X{i}') for i in range(29)) + (
            arm.UC_ARM64_REG_FP,
            arm.UC_ARM64_REG_LR,
        )
        u = uc.Uc(uc.UC_ARCH_ARM64, uc.UC_MODE_ARM)
        site_page = BASE + (site & ~0xFFF)
        mapped = set()
        for addr, sz in (
            (site_page, 0x2000),
            (BASE + AREA, 0x10000),
            (BASE + STATE, 0x1000),
            (OBJ_A, 0x2000),
            (OBJ_B, 0x2000),
            (STACK, 0x10000),
        ):
            if addr not in mapped:
                u.mem_map(addr, sz)
                mapped.add(addr)

        u.mem_write(BASE + AREA, struct.pack(f'<{len(words)}I', *words))
        ws, _ = puts[site]
        u.mem_write(BASE + site, struct.pack('<I', ws[0]))
        u.mem_write(BASE + STATE + state_off, struct.pack('<I', crowd_val))
        u.mem_write(OBJ_A, mem_a or bytes(0x2000))
        u.mem_write(OBJ_B, mem_b or bytes(0x2000))

        x_init = [regs.get(r, 0x3333000000000000 | (0x101 * (r + 1))) for r in range(31)]
        for r, val in enumerate(x_init):
            u.reg_write(x_regs[r], val)
        init_sp = STACK + 0x8000
        init_nzcv = 0x60000000
        u.reg_write(arm.UC_ARM64_REG_SP, init_sp)
        u.reg_write(arm.UC_ARM64_REG_NZCV, init_nzcv)

        u.emu_start(BASE + site, BASE + site + 4, count=80)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_PC), BASE + site + 4)
        self.assertEqual(u.reg_read(arm.UC_ARM64_REG_SP), init_sp)
        return [u.reg_read(x_regs[r]) for r in range(31)], x_init, u.reg_read(arm.UC_ARM64_REG_NZCV), init_nzcv

    def test_fail_closed_on_missing_state_or_found(self):
        res_nodist, _ = self._build_synthetic_with_dist()
        assert res_nodist is not None
        for bad_state in (0, None):
            ctx, words, puts, sites, env_rows = _make_ctx(state=bad_state)
            self.assertFalse(phive_crowd.emit_crowd_throttlers(ctx, res_nodist))
            self.assertEqual((words, puts, sites, env_rows), ([], {}, {}, []))
        for bad_found in (None, {}, {'calcskip': res_nodist['calcskip']}):
            ctx, words, puts, sites, env_rows = _make_ctx(state=STATE)
            self.assertFalse(phive_crowd.emit_crowd_throttlers(ctx, bad_found))
            self.assertEqual((words, puts, sites, env_rows), ([], {}, {}, []))

    def test_generic_emitter_matches_oot_patches_and_executes_arm64(self):
        res_nodist, res_dist = self._build_synthetic_with_dist()
        assert res_nodist is not None and res_dist is not None

        # Bit-exact parity with oot_patch.crowd_throttlers when given the same found dict and env name.
        ctx_g, wg, pg, sg, eg = _make_ctx()
        self.assertTrue(phive_crowd.emit_crowd_throttlers(ctx_g, res_dist, env_name='DM_OOT_CROWD'))
        ctx_o, wo, po, so, eo = _make_ctx()
        ctx_o.found = res_dist
        oot_patch.crowd_throttlers(ctx_o)
        self.assertEqual((wg, pg, sg, eg), (wo, po, so, eo))

        # Default env_name='DM_PHIVE_CROWD' emits all 7 sites for both dist and dist=None cases.
        ctx_d, wd, pd, _, ed = _make_ctx()
        self.assertTrue(phive_crowd.emit_crowd_throttlers(ctx_d, res_dist))
        self.assertEqual(ed, [('DM_PHIVE_CROWD', 0x2C0, 55, 1, 63)])
        self.assertEqual(len(pd), 7)

        ctx_n, wn, pn, _, en = _make_ctx()
        self.assertTrue(phive_crowd.emit_crowd_throttlers(ctx_n, res_nodist))
        self.assertEqual(en, [('DM_PHIVE_CROWD', 0x2C0, 23, 1, 31)])
        self.assertEqual(len(pn), 7)

        if uc is None:
            self.skipTest('unicorn not installed')

        # 1. CalcSkip with dist_reg across 0, 55, 63 (close <= 10 m vs far > 10 m, AreaNear vs Mid/Far)
        cs = res_dist['calcskip']
        dst_r, zone_r, dist_r = cs['regs']['dst'], cs['regs']['zone'], cs['regs']['dist']
        mem_iv = bytearray(0x2000)
        struct.pack_into('<I', mem_iv, 0, 1)
        for crowd_val, zone_val, dist_sq, want in (
            (0, 2, 400.0, 1),
            (55, 1, 25.0, 1),
            (55, 1, 400.0, 2),
            (55, 2, 25.0, 2),
            (63, 1, 400.0, 2),
            (63, 2, 25.0, 3),
        ):
            xa, xi, nz, nz0 = self._run_site(
                wd, pd, cs['site'], crowd_val,
                {0: OBJ_A, zone_r: zone_val, dist_r: _f32_bits(dist_sq)},
                bytes(mem_iv),
            )
            self.assertEqual(xa[dst_r], want, f'dist crowd={crowd_val} zone={zone_val} dist={dist_sq}')
            if crowd_val == 0:
                self.assertEqual(nz, nz0)
            for r in range(31):
                if r != dst_r:
                    self.assertEqual(xa[r], xi[r], f'x{r} clobbered')

        # 2. CalcSkip with dist=None across 0, 55, 63 (AreaNear stays 60 Hz; Mid/Far 30 Hz at 55, 20 Hz at 63)
        cs_n = res_nodist['calcskip']
        dst_n, zone_n = cs_n['regs']['dst'], cs_n['regs']['zone']
        for crowd_val, zone_val, want in (
            (0, 2, 1),
            (55, 1, 1),
            (55, 2, 2),
            (63, 1, 1),
            (63, 2, 3),
        ):
            xa, xi, _, _ = self._run_site(
                wn, pn, cs_n['site'], crowd_val,
                {0: OBJ_A, zone_n: zone_val},
                bytes(mem_iv),
            )
            self.assertEqual(xa[dst_n], want, f'nodist crowd={crowd_val} zone={zone_val}')

        # 3. ClothSkipNearest cap + Link protection across 0, 55, 63
        cm = res_dist['cloth_main']
        mem_bkt = bytearray(0x2000)
        struct.pack_into('<I', mem_bkt, cm['bucket_count_off'], 4)
        for label, flags, crowd_val, want in (
            ('crowd_off', 0x80, 0, 4),
            ('crowd_55', 0x80, 55, 1),
            ('crowd_63', 0x80, 63, 1),
            ('link_bit38_55', 0x80 | (1 << 38), 55, 4),
            ('link_no_calcskip_63', 1 << 22, 63, 4),
            ('event_bit0_63', 0x80 | 0x1, 63, 4),
        ):
            mem_lod = bytearray(0x2000)
            struct.pack_into('<Q', mem_lod, cm['lod_state_flags_off'], flags)
            xa, _, _, _ = self._run_site(
                wd, pd, cm['site'], crowd_val,
                {cm['regs']['bucket']: OBJ_A, cm['regs']['lod']: OBJ_B},
                bytes(mem_bkt), bytes(mem_lod),
            )
            self.assertEqual(xa[cm['regs']['dst']], want, label)

        # 4. Shadow hide (bit 2) and distant on-screen shadow fade (bit 4)
        sh = res_dist['shadow_hide'][0]
        mem_sh = bytearray(0x2000)
        mem_sh[sh['field_off']] = 0
        for crowd_val, want in ((0, 0), (55, 1), (63, 1)):
            xa, _, _, _ = self._run_site(
                wd, pd, sh['site'], crowd_val, {sh['regs']['param']: OBJ_A}, bytes(mem_sh),
            )
            self.assertEqual(xa[sh['regs']['dst']], want, f'shadow_hide crowd={crowd_val}')

        sf = res_dist['shadow_far'][0]
        for area, crowd_val, want in ((2, 0, 2), (2, 55, 1), (5, 55, 2), (2, 63, 1), (4, 63, 2)):
            mem_sf = bytearray(0x2000)
            mem_sf[sf['area_off']] = area
            mem_sf[sf['view_state_off']] = 2
            xa, _, _, _ = self._run_site(
                wd, pd, sf['site'], crowd_val, {sf['regs']['lod']: OBJ_A}, bytes(mem_sf),
            )
            self.assertEqual(xa[sf['regs']['dst']], want, f'shadow_far area={area} crowd={crowd_val}')


class PlayerEnvNewSwitches(unittest.TestCase):
    def test_five_new_switches_present_in_player_env_and_docs(self):
        header = (REPO / 'dm/ios/Sources/player_env.h').read_text(encoding='utf-8')
        body = header[header.index('dm_player_kept_keys'):header.index('dm_player_diagnostic_key')]
        kept = set(re.findall(r'"(DM_[A-Z0-9_]+)"', body))
        switches = {
            line.split('\t')[0]
            for line in (REPO / 'docs/env_switches.tsv').read_text(encoding='utf-8').splitlines()[1:]
            if line and not line.startswith('#')
        }
        for key in NEW_KEPT_SWITCHES:
            self.assertIn(key, kept, f'{key} missing from dm_player_kept_keys[] in player_env.h')
            self.assertIn(key, switches, f'{key} missing from docs/env_switches.tsv')
        self.assertIn('DM_OOT_CROWD', switches)
        self.assertIn('DM_PHIVE_CROWD', switches)


if __name__ == '__main__':
    unittest.main()
