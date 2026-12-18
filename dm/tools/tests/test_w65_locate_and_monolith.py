"""W65-4 tests: structural NSO 'locate' matcher, engine_patches locators, patch_nso dispatch,
and Monolith Soft FPS / region patchers (pure LF, zero DM_* switch drift)."""
import os
import runpy
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/tools'
sys.path.insert(0, str(TOOLS))

from nso_asm import ADDI, ADRP, B, LDRX, NOP
import engine_patches
import monolith_fps
import monolith_region
import nso_match

RET = 0xd65f03c0
MOV_X0_X23 = 0xaa1703e0
MOV_X0_XZR = 0xaa1f03e0


def _synth_image(functions, *, text_end=0x2000, size=0x4000, eh_off=0x2800):
    """Build a synthetic NSO-like module image with complete .eh_frame_hdr / .eh_frame FDEs."""
    img = bytearray(size)
    struct.pack_into('<I', img, 4, 0x20)
    img[0x20:0x24] = b'MOD0'
    struct.pack_into('<ii', img, 0x30, eh_off - 0x20, eh_off + 12 + len(functions) * 8 - 0x20)
    img[eh_off:eh_off + 4] = bytes((1, 0x1b, 3, 0x3b))
    cie = eh_off + 0x200
    struct.pack_into('<iI', img, eh_off + 4, cie - (eh_off + 4), len(functions))
    struct.pack_into('<II', img, cie, 16, 0)
    img[cie + 8:cie + 17] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
    for idx, (start, words) in enumerate(sorted(functions.items())):
        struct.pack_into('<' + 'I' * len(words), img, start, *words)
        fde = cie + 0x40 + idx * 24
        struct.pack_into('<ii', img, eh_off + 12 + idx * 8, start - eh_off, fde - eh_off)
        struct.pack_into('<IIiI', img, fde, 16, fde + 4 - cie, start - (fde + 8), len(words) * 4)
    return img


def _wrap_nso(img, *, text_end=0x2000, ro_off=0x2000, data_off=0x4000, build_id='ab' * 16):
    """Wrap raw image bytes in an uncompressed NSO0 header for patch_nso.py CLI tests."""
    ro_sz = data_off - ro_off
    data_sz = len(img) - data_off
    hdr = bytearray(0x100)
    hdr[0:4] = b'NSO0'
    struct.pack_into('<III', hdr, 0x10, 0x100, 0, text_end)
    struct.pack_into('<III', hdr, 0x20, 0x100 + ro_off, ro_off, ro_sz)
    struct.pack_into('<III', hdr, 0x30, 0x100 + data_off, data_off, data_sz)
    struct.pack_into('<III', hdr, 0x60, text_end, ro_sz, data_sz)
    hdr[0x40:0x50] = bytes.fromhex(build_id)
    return bytes(hdr) + bytes(img)


class StructuralLocateMatcherTests(unittest.TestCase):
    def test_adrp_add_target_and_locate_cut_and_errors(self):
        # Verify adrp_add_target decodes ADRP+ADD pairs and rejects mismatched registers.
        img = _synth_image({
            0x200: [ADRP(8, 0x200, 0x3456), ADDI(8, 8, 0x456), MOV_X0_X23, RET],
            0x300: [ADRP(9, 0x300, 0x3456), ADDI(10, 9, 0x456), MOV_X0_X23, RET],
            0x400: [B(0x400, 0x408), MOV_X0_X23, NOP, RET],
        })
        self.assertEqual(nso_match.adrp_add_target(img, 0x200), 0x3456)
        self.assertIsNone(nso_match.adrp_add_target(img, 0x300))

        # Structural 'locate' rule finding the unique function referencing 0x3456 via adrp+add.
        def locate_ref(module):
            hits = []
            for start, end in module.functions.items():
                for at in range(start, end - 4, 4):
                    if nso_match.adrp_add_target(module.image, at) == 0x3456:
                        hits.append(start)
                        break
            if len(hits) != 1:
                raise nso_match.MatchError(f'expected 1 ref to 0x3456, found {len(hits)}')
            return hits[0], [(8, 'e00317aa', 'e0031faa', 'clear arg')]

        mod = nso_match.Image(img, 0x2000)
        cuts = nso_match.resolve(mod, 0x2000, [{'name': 'ref-cut', 'locate': locate_ref}], lambda _: None)
        self.assertEqual([c[:3] for c in cuts], [(0x208, 'e00317aa', 'e0031faa')])

        # Missing match, ambiguous match, unverified start, duplicate function, and interior branch all fail closed.
        missing_msgs = []
        self.assertEqual(
            nso_match.resolve(
                mod, 0x2000,
                [{'name': 'miss', 'locate': lambda m: (_ for _ in ()).throw(nso_match.MatchError('missing'))}],
                missing_msgs.append,
            ),
            [],
        )
        self.assertTrue(any('[RED]' in m and 'missing' in m for m in missing_msgs))

        amb_msgs = []
        dup_rules = [
            {'name': 'amb', 'locate': lambda m: (0x200, [(8, 'e00317aa', 'e0031faa', 'a')])},
            {'name': 'amb', 'locate': lambda m: (0x300, [(8, 'e00317aa', 'e0031faa', 'b')])},
        ]
        self.assertEqual(nso_match.resolve(mod, 0x2000, dup_rules, amb_msgs.append), [])
        self.assertTrue(any('2 implementations match' in m for m in amb_msgs))

        with self.assertRaisesRegex(nso_match.MatchError, 'not a verified unwind function'):
            mod.match_patch({'name': 'bad-start', 'locate': lambda m: (0x204, [(0, '1f2003d5', '1f2003d5', 'x')])})
        with self.assertRaisesRegex(nso_match.MatchError, 'branch targets interior of cut'):
            mod.match_patch({'name': 'interior', 'locate': lambda m: (0x400, [(4, 'e00317aa1f2003d5', '1f2003d51f2003d5', '2w')])})

    def test_patch_nso_cli_dispatches_locate_cut_and_locate_stub(self):
        img = _synth_image({
            0x200: [MOV_X0_X23, RET],
            0x300: [NOP, RET],
        })
        nso_bytes = _wrap_nso(img, build_id='dd' * 16)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nso_path = root / 'main'
            nso_path.write_bytes(nso_bytes)
            gid = '0100000000000095'
            pdir = root / 'profiles' / gid
            pdir.mkdir(parents=True)
            (pdir / 'patches.py').write_text(
                'from nso_asm import B, NOP\n'
                'def locate_cut(m):\n'
                '    return (0x200, [(0, "e00317aa", "e0031faa", "located cut via cli")])\n'
                'def locate_stub_fn(m):\n'
                '    return (0x300, {"off": 0})\n'
                'def emit_stub(ctx):\n'
                '    site = ctx.base + ctx.found["off"]\n'
                '    ctx.site(site, "1f2003d5")\n'
                '    at = ctx.here(); ctx.emit(NOP); ctx.emit(B(ctx.here(), site + 4))\n'
                '    ctx.put(site, [B(site, at)], "located stub via cli")\n'
                'MATCH_CUTS = {"main": [{"name": "w65 locate cut", "locate": locate_cut}]}\n'
                'MATCH_STUBS = {"main": [{"name": "w65 locate stub", "anchor": "synthetic", '
                '"locate": locate_stub_fn, "stub": emit_stub, "reviewed": [{"off": 0}]}]}\n',
                encoding='utf-8',
            )
            out = root / 'out'
            out.mkdir()
            env = {**os.environ, 'DM_GAME': gid, 'DM_GAMES_DIR': str(root / 'profiles')}
            res = subprocess.run(
                [sys.executable, str(TOOLS / 'patch_nso.py'), str(nso_path), str(out), 'main'],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            cuts_tsv = (out / 'main.cuts.tsv').read_text(encoding='utf-8')
            self.assertIn('located cut via cli [function match]', cuts_tsv)
            self.assertIn('located stub via cli [function match]', cuts_tsv)
            self.assertNotIn('[RED]', res.stdout + res.stderr)
            patched = (out / 'main.patched.bin').read_bytes()
            self.assertEqual(struct.unpack_from('<I', patched, 0x200)[0], MOV_X0_XZR)


class DownstreamPreservationTests(unittest.TestCase):
    def test_engine_patches_preserves_nx18_rules_and_adds_locate_helpers(self):
        ns = runpy.run_path(str(TOOLS / 'engine_patches.py'))
        self.assertEqual({k for k in ns if k.isupper()}, {'MATCH_CUTS'})
        # All MATCH_CUTS and engine_match_stubs rules validate cleanly.
        for rules in ns['MATCH_CUTS'].values():
            for rule in rules:
                nso_match.validate(rule)
        self.assertGreaterEqual(len(ns['engine_match_stubs']['main']), 10)
        for rules in ns['engine_match_stubs'].values():
            for rule in rules:
                nso_match.validate_stub(rule)
        # NX18 downstream exports remain intact.
        for name in (
            'check_redengine_va_reserve', 'check_lets_go_period_table',
            'lets_go_frame_periods', 'lets_go_frame_period_binding',
            'locate_monolith_region_lock', 'locate_monolith_region_lock_s2',
            'locate_unity_2018_threaded_stream_buffer', '_locate_snowdrop_unused_slot_pool',
        ):
            self.assertIn(name, ns, f'missing expected engine_patches symbol {name}')

    def test_nso_match_and_patch_nso_downstream_hooks_intact(self):
        for fn in ('validate_gates', 'resolve_gates', 'validate_survey', 'survey', 'adrp_add_target', 'locate_stubs'):
            self.assertTrue(hasattr(nso_match, fn), f'missing nso_match.{fn}')
        self.assertTrue(hasattr(nso_match.Image, 'gate_recipe'))
        self.assertTrue(hasattr(nso_match.Image, 'match_gates'))
        self.assertTrue(hasattr(nso_match.Image, 'locate_callee'))
        p_src = (TOOLS / 'patch_nso.py').read_text(encoding='utf-8')
        for tok in ('MATCH_OBS', 'MATCH_SURVEY', 'X18_RENAME', 'LIVE_SCALE', 'DMG1',
                    'check_cut_interior_branches', 'SDK_MATCH_STUBS', 'MONOLITH_INTERVAL', 'FPS_CUT_MODE'):
            self.assertIn(tok, p_src, f'patch_nso.py missing expected hook {tok}')


class MonolithPatchersTests(unittest.TestCase):
    def test_monolith_fps_find_and_cli_fixups_emission(self):
        # Reuse the synthetic Monolith image generator from test_monolith_fps.
        sys.path.insert(0, str(REPO / 'dm/tools/tests'))
        import test_monolith_fps as tmf
        img, _ = tmf.image(interleaved=True, literal=True, margin=True, fcsel_two=True)
        off, why = monolith_fps.find(bytes(img), tmf.TEXT, tmf.RO, tmf.DATA)
        self.assertEqual(off, tmf.GLOBAL, why)
        mod = nso_match.Image(img, tmf.TEXT)
        setter = monolith_fps.locate_interval_setter(mod, expected_current=tmf.GLOBAL)
        self.assertEqual(setter, tmf.SETTER)
        adrp_off, ldr_off = monolith_fps.setter_current_got_offsets(mod, setter)
        self.assertEqual((adrp_off, ldr_off), (0, 4))

        # End-to-end patch_nso.py CLI run emits MONOLITH_INTERVAL in main.fixups.tsv.
        nso_bytes = _wrap_nso(img, text_end=tmf.TEXT, ro_off=tmf.RO, data_off=tmf.DATA, build_id='ee' * 16)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            nso_path = root / 'main'
            nso_path.write_bytes(nso_bytes)
            out = root / 'out'
            out.mkdir()
            res = subprocess.run(
                [sys.executable, str(TOOLS / 'patch_nso.py'), str(nso_path), str(out), 'main'],
                capture_output=True, text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            fixups = (out / 'main.fixups.tsv').read_text(encoding='utf-8')
            self.assertIn(f'# MONOLITH_INTERVAL\t{tmf.GLOBAL:#x}\n', fixups)

    def test_monolith_region_find_and_compact_arena_locate(self):
        sys.path.insert(0, str(REPO / 'dm/tools/tests'))
        import test_monolith_region as tmr
        off, count, why = monolith_region.find(tmr.build_image(callers='thunk2'), tmr.TEXT)
        self.assertEqual((off, count), (tmr.WRAP, 2), why)

        # Synthetic 60 GB wrapper + first-arena bump function for locate_compact_region_and_arena().
        sub_reg = 10
        arena_words = [
            int.from_bytes(bytes.fromhex('e98340b2'), 'little'),
            int.from_bytes(bytes.fromhex('4900a0f2'), 'little'),
            0xb25f7be0 | sub_reg,
            0xf2bfffc0 | sub_reg,
            int.from_bytes(bytes.fromhex('2800c0f2'), 'little'),
            RET,
        ]
        wrap_words = [
            monolith_region.MOV_X0_60G,
            monolith_region.MOV_W1_1,
            monolith_region.MOV_W2_WZR,
            B(0x20c, 0x300),
        ]
        img = _synth_image({0x200: wrap_words, 0x300: arena_words})
        rule = {'name': 'monolith compact', 'alias_only': True, 'locate': monolith_region.locate_compact_region_and_arena}
        alias = set()
        cuts = nso_match.resolve(img, 0x2000, [rule], lambda _: None, alias_only=alias)
        self.assertEqual(len(cuts), 6)
        self.assertEqual(cuts[0][:3], (0x200, 'e001c0d2', '2000c0d2'))
        self.assertEqual(len(alias), 6)


class HygieneTests(unittest.TestCase):
    def test_env_switches_check_and_pure_lf(self):
        res = subprocess.run(
            [sys.executable, str(TOOLS / 'env_switches.py'), '--check'],
            cwd=str(REPO), capture_output=True, text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        owned = (
            'dm/tools/nso_match.py',
            'dm/tools/engine_patches.py',
            'dm/tools/patch_nso.py',
            'dm/tools/monolith_fps.py',
            'dm/tools/monolith_region.py',
            'dm/tools/tests/test_nso_match.py',
            'dm/tools/tests/test_monolith_fps.py',
            'dm/tools/tests/test_monolith_region.py',
            'dm/tools/tests/test_w65_locate_and_monolith.py',
        )
        for rel in owned:
            raw = (REPO / rel).read_bytes()
            self.assertNotIn(b'\r', raw, f'{rel} contains CR byte')


if __name__ == '__main__':
    unittest.main()
