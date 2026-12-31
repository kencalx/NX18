"""The rewriter's per-build patch files (dm/tools/sdk_patches.py, dm/games/<id>/patches.py, loaded by dm/tools/patch_nso.py): no build ID is claimed twice, every entry has
the form patch_nso.py expects, a game's file names only builds of its own profile's non-sdk modules, sdk_patches.py only sdk modules some profile ships; and the NSP script's
rewrite step keys its reuse on the patch files of the game's builds only. No game files needed (temporary files only in a temporary folder)."""
import ast
import glob
import importlib.util
import os
from pathlib import Path
import re
import shutil
import struct
import sys
import tempfile
import types
from typing import Any
import runpy
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools')); sys.path.insert(0, str(REPO / 'dm/games'))
import game   # noqa: E402
import docs_patches   # noqa: E402

FILES = [REPO / 'dm/tools/sdk_patches.py'] + sorted((REPO / 'dm/games').glob('*/patches.py'))


def load(path, n):
    spec = importlib.util.spec_from_file_location(f'patches_{n}', path); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    return m


MODS = {p: load(p, n) for n, p in enumerate(FILES)}
HEX = re.compile(r'[0-9a-f]+$')

# Execute the driver's actual file discovery and registry without loading a game image.
source = REPO / 'dm/tools/patch_nso.py'; tree = ast.parse(source.read_text())
start = next(i for i, n in enumerate(tree.body) if isinstance(n, ast.Assign) and ast.unparse(n.targets[0]) == 'SHARED')   # the shared files, then PATCH_FILES
end = next(i for i, n in enumerate(tree.body[start:], start) if isinstance(n, ast.Assign) and ast.unparse(n.targets[0]) == 'BUILD_ID')
REGISTRY_CODE = compile(ast.Module(body=tree.body[start:end], type_ignores=[]), str(source), 'exec')


def builds_of(g):   # {build ID: module name} of a profile's build rows (a profile or its title ID)
    return {bid: m for row in (game.load(g) if isinstance(g, str) else g).builds().values() for m, bid in row.items() if m != 'display'}


class Registry(unittest.TestCase):
    def test_no_build_claimed_twice(self):
        for kind in ('CUTS', 'ALIAS_CUTS', 'OBS', 'FRAME_STEP', 'STUBS', 'CAPABILITIES', 'X18_RENAME'):
            seen = {}
            for p, m in MODS.items():
                for bid in getattr(m, kind, {}):
                    self.assertNotIn(bid, seen, f'{kind} of {bid} in {seen.get(bid)} and {p}'); seen[bid] = p

    def test_entry_forms(self):
        for p, m in MODS.items():
            for bid, cuts in getattr(m, 'CUTS', {}).items():
                self.assertRegex(bid, r'^[0-9a-f]{32}$')
                for off, ob, nb, why in cuts:
                    self.assertTrue(isinstance(off, int) and HEX.match(ob) and HEX.match(nb) and len(ob) == len(nb) and len(ob) % 8 == 0 and why, f'{p} {bid} {off:#x}')
            for bid, offs in getattr(m, 'ALIAS_CUTS', {}).items():
                self.assertRegex(bid, r'^[0-9a-f]{32}$')
                own = {c[0] for c in getattr(m, 'CUTS', {}).get(bid, [])}
                self.assertTrue(offs and len(offs) == len(set(offs)) and set(offs) <= own, f'{p} ALIAS_CUTS {bid}: not offsets of its CUTS')
            for bid, gates in getattr(m, 'OBS', {}).items():
                for off, oid, word, why in gates:
                    self.assertTrue(isinstance(off, int) and isinstance(oid, int) and HEX.match(word) and len(word) == 8 and why, f'{p} {bid} {off:#x}')
            for kind in ('FRAME_STEP', 'STUBS'):
                for bid, fn in getattr(m, kind, {}).items():
                    self.assertTrue(callable(fn), f'{p} {kind} {bid}')
            for bid, fn in getattr(m, 'STUBS', {}).items():   # a switch page for a main's STUBS without a frame step (switches = True, patch_nso.py SW_WANT): never with a FRAME_STEP of the build
                if hasattr(fn, 'switches'): self.assertTrue(fn.switches is True and bid not in getattr(m, 'FRAME_STEP', {}), f'{p} STUBS {bid} switches')
            for bid, rows in getattr(m, 'X18_RENAME', {}).items():   # (start, end, 'sha256:<digest of the function's bytes>', what): patch_nso.py "x18 rename"
                self.assertRegex(bid, r'^[0-9a-f]{32}$')
                for start, end, digest, what in rows:
                    self.assertTrue(isinstance(start, int) and isinstance(end, int) and 0 <= start < end and start % 4 == 0 and end % 4 == 0 and what, f'{p} X18_RENAME {bid} {start:#x}')
                    self.assertRegex(digest, r'^sha256:[0-9a-f]{64}$', f'{p} X18_RENAME {bid} {start:#x}')
                self.assertEqual(len({r[0] for r in rows}), len(rows), f'{p} X18_RENAME {bid}: a function twice')
            for bid, names in getattr(m, 'CAPABILITIES', {}).items():
                self.assertRegex(bid, r'^[0-9a-f]{32}$')
                self.assertEqual(len(names), len(set(names)))
                for name in names: self.assertRegex(name, r'^[A-Z][A-Z0-9_]*$')
            self.assertFalse({k for k in vars(m) if k.isupper() and k not in ('CUTS', 'ALIAS_CUTS', 'OBS', 'FRAME_STEP', 'STUBS', 'CAPABILITIES', 'MATCH_CUTS', 'MATCH_FRAME_STEP', 'MATCH_STUBS', 'MATCH_OBS', 'MATCH_SURVEY', 'BINDING', 'MOD_NATIVE', 'MOD_NATIVE_OFFERED', 'X18_RENAME')} - set(dir(__import__('nso_asm'))),
                             f'{p}: a table patch_nso.py does not read')   # MOD_NATIVE, MOD_NATIVE_OFFERED: game_mods.py reads them (a mod's records the stubs carry; a role offered with no mod)
            # every patch file states each patch's binding (docs_patches.py "Binding"), and no goal is tighter than the binding now
            self.assertTrue(getattr(m, 'BINDING', None), f'{p}: no BINDING (docs/agents/game-patches.md, "Binding")')
            for e in m.BINDING: self.assertIsNone(docs_patches.binding_error(e, own=p.name == 'patches.py'), f'{p}')

    def test_unreviewed_goals_stay_in_a_games_own_build_bound_patches(self):
        e = {'what': 'a cut', 'now': 'build', 'goal': 'unreviewed', 'purpose': 'memory', 'why': 'found at bring-up'}
        self.assertIsNone(docs_patches.binding_error(e, own=True))
        self.assertIsNotNone(docs_patches.binding_error(e))   # sdk_patches.py, host rows, translator rules and switches review theirs
        self.assertIsNotNone(docs_patches.binding_error(dict(e, now='game'), own=True))
        self.assertIsNotNone(docs_patches.binding_error(dict(e, blocked='why'), own=True))
        self.assertEqual(docs_patches.status(e), 'unreviewed')
        reviewed = (dict(e, goal='sdk'), [], {'a', 'b'})
        self.assertLess(docs_patches.payoff(reviewed), docs_patches.payoff((e, [], {'a', 'b', 'c'})))   # after every reviewed gap

    def test_function_match_rules(self):
        from nso_match import validate
        for p, m in MODS.items():
            for module, rules in getattr(m, 'MATCH_CUTS', {}).items():
                if p.name == 'sdk_patches.py':   # SDK-wide: Nintendo's sdk module of any game
                    self.assertEqual(module, 'sdk')
                else:
                    self.assertEqual(p.name, 'patches.py')
                    if (p.parent / 'game.tsv').is_file():
                        self.assertIn(module, game.load(p.parent.name).words('modules'))
                    else:
                        self.assertIn(module, ('main',) + tuple(f'subsdk{i}' for i in range(10)))
                    self.assertNotEqual(module, 'sdk', 'SDK fixes belong in sdk_patches.py, for every game')
                self.assertTrue(rules)
                for rule in rules: validate(rule)

    def test_function_matched_gates(self):
        # observation gates placed by function (MATCH_OBS), in a game's own patches.py: each rule valid (nso_match.validate_gates)
        from nso_match import validate_gates
        for p, m in MODS.items():
            for module, rules in getattr(m, 'MATCH_OBS', {}).items():
                self.assertEqual(p.name, 'patches.py', f'{p}: gates placed by function belong to a game')
                if (p.parent / 'game.tsv').is_file():
                    self.assertIn(module, game.load(p.parent.name).words('modules'), f'{p}: MATCH_OBS of {module!r}, a module the profile lacks (patch_nso.py would never read it)')
                else:
                    self.assertIn(module, ('main',) + tuple(f'subsdk{i}' for i in range(10)), f'{p}: MATCH_OBS of {module!r}')
                self.assertTrue(rules)
                for rule in rules: validate_gates(rule)

    def test_engine_rules(self):
        # engine-wide rules (engine_patches.py): function-matched cuts of a game's own modules, never of Nintendo's sdk, whatever the profile
        from nso_match import validate
        m = runpy.run_path(str(REPO / 'dm/tools/engine_patches.py'))
        self.assertTrue(m['MATCH_CUTS'])
        self.assertFalse({k for k in m if k.isupper()} - {'MATCH_CUTS'}, 'engine_patches.py holds only MATCH_CUTS: no build-keyed tables')
        for module, rules in m['MATCH_CUTS'].items():
            self.assertNotEqual(module, 'sdk', "Nintendo's SDK fixes belong in sdk_patches.py")
            for rule in rules: validate(rule)

    def test_function_surveys(self):
        # read-only surveys (MATCH_SURVEY), in a game's own patches.py, of a module its profile loads, each valid (nso_match.validate_survey), beside a MATCH_CUTS rule they serve
        from nso_match import validate_survey
        for p, m in MODS.items():
            for module, entries in getattr(m, 'MATCH_SURVEY', {}).items():
                self.assertEqual(p.name, 'patches.py', f'{p}: surveys belong to a game')
                if (p.parent / 'game.tsv').is_file():
                    self.assertIn(module, game.load(p.parent.name).words('modules'))
                else:
                    self.assertIn(module, ('main',) + tuple(f'subsdk{i}' for i in range(10)))
                self.assertTrue(getattr(m, 'MATCH_CUTS', {}).get(module), f'{p}: a survey of {module!r} runs only after a MATCH_CUTS rule of it misses')
                for entry in entries: validate_survey(entry)

    def test_xenoblade_x_switch_2_allocator_cuts(self):
        # Xenoblade Chronicles X Switch 2 Edition 2.0.0: its own cuts of the allocator's outer region (main+0xadbb84, 16 bytes) and first arena (main+0xae37a0, 604 bytes), registered
        # for its main and the same by function for a later build; upstream's Switch 1 rule (696- and 16-byte fingerprints, NXNative b32d0bf3b) is retired. The outer region is 12 GB
        # (movz x0,#0x3,lsl#32), which the profile's alias region holds beside the SDK's node area and the game's 64 MB region (test_xcx_s2_arena.py checks the words' values)
        m = MODS[REPO / 'dm/games/0400453019AA8001/patches.py']
        self.assertEqual(list(m.CUTS), ['cecd404955035a51747c746cfa652e10'])
        self.assertIn('main=cecd404955035a51747c746cfa652e10', (REPO / 'dm/games/0400453019AA8001/game.tsv').read_text(encoding='utf-8'), "the profile's 2.0.0 main")
        (rule,) = m.MATCH_CUTS['main']
        outer, arena = rule['functions']
        self.assertEqual((arena['size'], arena['fingerprints']), (604, ['aa8756fd14c0b5bf53405cfcf03047baad5afb53c780c9845f1e2cacb4ecf1ab']))
        self.assertEqual((outer['size'], outer['fingerprints']), (16, ['05434e5717139c8b8a8da0123b9ab4f78e7af757ee67cb86c446b4a027f0741d']))
        self.assertNotIn('b00403a9284d46d15659fc765ce9c0d0474170eb6b9fe2369a4fb69f5458bba2', str(m.MATCH_CUTS), 'the Switch 1 rule is retired')
        # the rule gives back 2.0.0's registered rows exactly, at the two functions' starts there
        by_rule = [(0xadbb84 + o, a, b) for o, a, b, _ in outer['cuts']] + [(0xae37a0 + o, a, b) for o, a, b, _ in arena['cuts']]
        self.assertEqual(by_rule, [c[:3] for c in m.CUTS['cecd404955035a51747c746cfa652e10']])
        (off, old, new, _), = outer['cuts']
        word = struct.unpack('<I', bytes.fromhex(new))[0]
        self.assertEqual((off, old), (0, 'e001c0d2'))
        self.assertEqual(word & 0xffe0001f, 0xd2c00000, 'movz x0, #imm, lsl #32')
        region = ((word >> 5) & 0xffff) << 32
        self.assertEqual(region, 12 << 30)
        g = game.load('0400453019AA8001')
        alias, reserve, stack = g.int('mem_alias'), g.int('mem_reserve'), g.int('mem_stack')
        self.assertLessEqual(0x3e00000 + region + (64 << 20) + (256 << 20), alias, 'node area, the 12 GB region, the 64 MB region and room for later ones')
        self.assertEqual(reserve - alias - stack - 0x10000000, 128 << 20, 'the heap region as before the larger alias region')
        self.assertLessEqual(reserve, 0x550000000, "no larger than Fire Emblem Fortune's Weave's block, which plays on the iPhone 18 Pro Max")
        # the startup probe maps up to the region's size and keeps what it reached only when a map fails: the region must be larger than the pool, with the pool limit on
        self.assertGreater(region, g.int('app_pool'))
        self.assertEqual(g.get('mem_map_limit'), 'on')

    def test_unity_stream_buffer_writer_sleep_fingerprints(self):
        # the writer-sleep function's fingerprints: FFCC 1.0.3, Raging Loop / FFCC 1.0.0's log helper, a third body, and Thronebreaker 1.0.2's (upstream ffe0d357b); one cut, the same
        # ldr -> ldar at +0x168 for all of them (a fingerprint is a whole function, so one of another body never reaches the cut's check bytes)
        m = runpy.run_path(str(REPO / 'dm/tools/engine_patches.py'))
        rule = next(r for r in m['MATCH_CUTS']['main'] if r['name'].startswith('Unity 2018 ThreadedStreamBuffer'))
        sleep = next(f for f in rule['functions'] if f['size'] == 576)
        self.assertEqual(len(sleep['fingerprints']), 4)
        self.assertEqual(len(set(sleep['fingerprints'])), 4, 'no fingerprint twice')
        self.assertIn('e1bff2e6d23005e70825edfaa2b79abb67f475c3615a6d364cebc76befd49815', sleep['fingerprints'])   # Thronebreaker 1.0.2 main+0x2ba7290
        self.assertEqual([c[:3] for c in sleep['cuts']], [(0x168, '290140b9', '29fddf88')])
        self.assertEqual(sum(len(f['cuts']) for f in rule['functions']), 8, 'eight sites in four functions')

    def test_redengine_va_reserve_check(self):
        # check_redengine_va_reserve accepts a bl at +0x14 targeting a standard PLT stub for nn::os::AllocateAddressRegion and rejects wrong symbols or non-PLT targets
        import struct
        from nso_match import MatchError
        m = runpy.run_path(str(REPO / 'dm/tools/engine_patches.py'))
        check = m['check_redengine_va_reserve']
        rules = [r for r in m['MATCH_CUTS']['main'] if r['name'].startswith('REDengine 3 virtual address reservation')]
        self.assertEqual(len(rules), 2)
        for r in rules:
            self.assertTrue(r.get('alias_only'))

        def make_module(sym_name, valid_plt=True):
            img = bytearray(0x6000)
            # MOD0 at 0x1000 pointing to DT_DYNAMIC at 0x1100
            struct.pack_into('<I', img, 4, 0x1000)
            img[0x1000:0x1004] = b'MOD0'
            struct.pack_into('<i', img, 0x1004, 0x100)
            # DT_DYNAMIC at 0x1100: DT_STRTAB(5)=0x2000, DT_SYMTAB(6)=0x2200, DT_JMPREL(23)=0x2400, DT_PLTRELSZ(2)=24
            dyn = [(5, 0x2000), (6, 0x2200), (23, 0x2400), (2, 24), (0, 0)]
            for i, (t, v) in enumerate(dyn):
                struct.pack_into('<qQ', img, 0x1100 + i * 16, t, v)
            raw = sym_name.encode('ascii') + b'\0'
            img[0x2001:0x2001 + len(raw)] = raw
            # Sym 1 at 0x2200 + 24: st_name=1
            struct.pack_into('<I', img, 0x2218, 1)
            # JMPREL entry at 0x2400: r_offset=got=0x3008, r_info=(1<<32)|1026
            struct.pack_into('<QQq', img, 0x2400, 0x3008, (1 << 32) | 1026, 0)
            # Function at 0x200: bl at 0x214 -> plt at 0x400 (imm26 = (0x400-0x214)//4 = 0x7b)
            struct.pack_into('<I', img, 0x214, 0x94000000 | ((0x400 - 0x214) // 4))
            # PLT stub at 0x400: adrp x16, #0x3000; ldr x17, [x16, #8]; add x16, x16, #8; br x17
            # adrp x16 from page 0x0 to page 0x3000: imm=3 -> immlo=3, immhi=0 -> 0xf0000010
            struct.pack_into('<IIII', img, 0x400,
                             0xf0000010,
                             0xf9400611 if valid_plt else 0xd503201f,
                             0x91002210,
                             0xd61f0220)
            return docs_patches.types.SimpleNamespace(image=img, text_end=0x1000)

        check(make_module('_ZN2nn2os21AllocateAddressRegionEPmm'), 0x200)
        with self.assertRaises(MatchError):
            check(make_module('_ZN2nn2os17FreeAddressRegionEm'), 0x200)
        with self.assertRaises(MatchError):
            check(make_module('_ZN2nn2os21AllocateAddressRegionEPmm', valid_plt=False), 0x200)

    def test_function_matched_frame_steps(self):
        # one frame step per main, in a game's own patches.py; its stub writes only inside the function it was matched by and the other functions it names (docs_patches.frame_step_sites
        # with that base), and writes no site in another function it could not find (ctx.others[label] None)
        from nso_match import validate_stub
        for p, m in MODS.items():
            for module, rules in getattr(m, 'MATCH_FRAME_STEP', {}).items():
                self.assertEqual((p.name, module), ('patches.py', 'main'), f'{p}')
                self.assertTrue(rules); self.assertEqual(len({r['name'] for r in rules}), 1, f'{p}: a main has one frame step')
                for rule in rules:
                    validate_stub(rule)
                    if 'calls' in rule:   # anchored: with each reviewed result of its find, the stub writes at the function's start plus the offset it found
                        for found in rule['reviewed']:
                            sites, _, in_others, _ = docs_patches.frame_step_sites(rule['stub'], base=0x100000, others=rule.get('others', ()), found=found)
                            self.assertTrue(sites or any(in_others.values()), f'{p}: {rule["name"]} writes no site')
                            self.assertTrue(all(0x100000 <= off < 0x100000 + 0x1000000 for off, _ in sites), f'{p}: {rule["name"]} writes outside its function')
                            for label, got in in_others.items():
                                self.assertTrue(all(0 <= off < 0x1000000 for off, _ in got), f'{p}: {label} writes outside its function')
                        continue
                    sites, _, in_others, _ = docs_patches.frame_step_sites(rule['stub'], base=0x100000, others=rule.get('others', {}))
                    self.assertTrue(sites, f'{p}: {rule["name"]} writes no site')
                    for off, why in sites: self.assertTrue(0x100000 <= off < 0x100000 + rule['size'], f'{p}: {rule["name"]} site {off:#x} outside its function')
                    for label, got in in_others.items():   # a function named only as a precondition (its fields read) has no site
                        for off, why in got: self.assertTrue(0 <= off < rule['others'][label]['size'], f'{p}: {label} site {off:#x} outside its function')
                    if rule.get('others'):   # none found: the stub leaves those parts out
                        rest = []
                        ctx = docs_patches.types.SimpleNamespace(here=lambda: 0x8000000, emit=lambda w: None, site=lambda off, orig: None, put=lambda off, words, why, rest=rest: rest.append(off),
                                                                 state=0x9000000, render_scale=0, step_max=0, base=0x100000, others={label: None for label in rule['others']}, capabilities=set())
                        rule['stub'](ctx)
                        self.assertTrue(all(0x100000 <= off < 0x100000 + rule['size'] for off in rest), f'{p}: {rule["name"]} writes outside its function without its others')

    def test_mario_kart_world_declares_its_largest_step(self):
        # its stub caps the step it gives the game at 2 (mov w8,#2; csel ls), the game's own intervals, and says so (ctx.step_max), or the host holds frames 3 vsyncs while the game
        # steps 2 (slow motion) and loses the debt it pays back with a step of 3 (upstream NXNative 1e3fd031)
        m = MODS[REPO / 'dm/games/0400C3F00006E000/patches.py']
        words = []
        ctx = docs_patches.types.SimpleNamespace(here=lambda: 0x8000000, emit=words.append, site=lambda off, orig: None, put=lambda off, words, why: None, state=0x9000000,
                                                 render_scale=0, step_max=0, base=0x100000, others={}, found=None, capabilities=set(), address=lambda off: 0)
        m.MATCH_FRAME_STEP['main'][0]['stub'](ctx)
        self.assertIn(0x52800048, words)   # mov w8,#2: the cap
        self.assertEqual(ctx.step_max, 2)

    def test_sdk_wide_rules_change_what_their_names_say(self):
        # the rules were taken from registered SDK cuts, and the builds they reproduce exactly have no row any more: each cut replaces the constant its rule names (0x3fe00000, the node
        # area; 0x400000, 0x2000000 and 0x40000000, the alignments of the 4 MB, 32 MB and 1 GB classes; as movz or orr from wzr) with the reviewed one (62 MB; SDK 20's 2 MB) in the same register
        m = MODS[REPO / 'dm/tools/sdk_patches.py']
        words = {m.node_area: ({'08fca752', '09fca752', 'e8230b32', 'e9230b32'}, {'087ca052', '097ca052'}),
                 m.alignment: ({'0808a052', 'e8030a32', '0b40a052', 'eb030732', '0a00a852', 'ea030232'}, {'0804a052', '0b04a052', '0a04a052'})}
        for rule in m.MATCH_CUTS['sdk']:
            old_words, new_words = words[rule['name']]
            for delta, old, new, why in rule['cuts']:
                self.assertIn(old, old_words, why); self.assertIn(new, new_words, why)
                self.assertEqual(int(old[:2], 16) & 31, int(new[:2], 16) & 31, why)

    def test_game_files_name_their_own_builds(self):
        for p, m in MODS.items():
            if p.name != 'patches.py' or not (p.parent / 'game.tsv').is_file(): continue
            own = builds_of(p.parent.name)
            for kind in ('CUTS', 'OBS', 'FRAME_STEP', 'STUBS', 'CAPABILITIES', 'X18_RENAME'):
                for bid in getattr(m, kind, {}):
                    self.assertIn(bid, own, f'{p}: {kind} of {bid}, which is no build of profile {p.parent.name}')
                    self.assertNotEqual(own[bid], 'sdk', f'{p}: {bid} is an sdk build; its patches go in dm/tools/sdk_patches.py')

    def test_sdk_file_names_sdk_builds(self):
        sdk = {bid for g in game.all_games() for bid, m in builds_of(g).items() if m == 'sdk'}
        m = MODS[REPO / 'dm/tools/sdk_patches.py']
        self.assertFalse(getattr(m, 'OBS', {}) or getattr(m, 'FRAME_STEP', {}) or getattr(m, 'STUBS', {}))
        for bid in m.CUTS: self.assertIn(bid, sdk, f'sdk_patches.py: {bid} is no sdk build of any profile')


# The render-scale stubs that read the host's live factor at state +0x14 (heat ladder step 4, hle_nvn.c scale_set): run on a small evaluator of the instructions they use, with
# the player's Render scale at +0x10, the factor at +0x14 and the game's own scale in its register, so what each combination draws at is checked, not only the words
AREA, STATE = 0x8000000, 0x9000000
def f32(x): return struct.unpack('<f', struct.pack('<f', x))[0]


def a64(code, pc, x, s, mem, stop):
    """Run the stub's words (code at AREA) from pc until a branch leaves the patch area: returns that target; x / s (registers) and the flags change in place. mem(addr, size)
    reads memory. Only the instructions the render-scale stubs use: adrp, ldr (unsigned offset: w, x, s), fcmp, b.cond, b, cbz / cbnz, fmov (immediate, register, from w),
    fmul, fminnm, mov (movz) and eor w8,w8,#0x3f800000"""
    n = z = c = v = 0
    for _ in range(200):
        if not AREA <= pc < AREA + len(code): return pc
        w = struct.unpack_from('<I', code, pc - AREA)[0]; nxt = pc + 4
        rd, rn, rm = w & 31, (w >> 5) & 31, (w >> 16) & 31
        sx = lambda val, bits: val - (1 << bits) if val & 1 << (bits - 1) else val
        if w & 0x9f000000 == 0x90000000:   # adrp
            x[rd] = (pc & ~0xfff) + (sx(((w >> 5) & 0x7ffff) << 2 | (w >> 29) & 3, 21) << 12)
        elif w & 0x3b400000 == 0x39400000:   # ldr (unsigned offset)
            size, fp = w >> 30, (w >> 26) & 1; a = x[rn] + (((w >> 10) & 0xfff) << size)
            if fp: assert size == 2; s[rd] = struct.unpack('<f', mem(a, 4))[0]
            else: x[rd] = int.from_bytes(mem(a, 1 << size), 'little')
        elif w & 0xffe0fc17 == 0x1e202000:   # fcmp s, s / #0.0
            a, b = s[rn], 0.0 if w & 8 else s[rm]
            n, z, c, v = (1, 0, 0, 0) if a < b else (0, 1, 1, 0) if a == b else (0, 0, 1, 0) if a > b else (0, 0, 1, 1)
        elif w & 0xff000010 == 0x54000000:   # b.cond
            cond = w & 15; take = {0: z, 1: not z, 0xa: n == v, 0xb: n != v, 0xc: not z and n == v, 0xd: z or n != v}[cond]
            if take: nxt = pc + 4 * sx((w >> 5) & 0x7ffff, 19)
        elif w & 0xfc000000 == 0x14000000: nxt = pc + 4 * sx(w & 0x3ffffff, 26)   # b
        elif w & 0xfe000000 == 0x34000000:   # cbz / cbnz (32-bit)
            if ((x[rd] & 0xffffffff) == 0) != bool(w & 0x01000000): nxt = pc + 4 * sx((w >> 5) & 0x7ffff, 19)
        elif w & 0xff201fe0 == 0x1e201000:   # fmov s, #imm
            i8 = (w >> 13) & 0xff; b6 = (i8 >> 6) & 1
            s[rd] = struct.unpack('<f', struct.pack('<I', (i8 >> 7) << 31 | ((1 - b6) << 7 | (0x1f if b6 else 0) << 2 | (i8 >> 4) & 3) << 23 | (i8 & 15) << 19))[0]
        elif w & 0xfffffc00 == 0x1e204000: s[rd] = s[rn]   # fmov s, s
        elif w & 0xffe0fc00 == 0x1e200800: s[rd] = f32(s[rn] * s[rm])   # fmul
        elif w & 0xffe0fc00 == 0x1e207800: s[rd] = min(s[rn], s[rm])   # fminnm (no NaN here)
        elif w == 0x52091908: x[8] = (x[8] ^ 0x3f800000) & 0xffffffff   # eor w8,w8,#0x3f800000
        elif w & 0xff800000 == 0x52800000: x[rd] = ((w >> 5) & 0xffff) << (16 * ((w >> 21) & 3))   # mov (movz) w, #imm
        elif w & 0xfffffc00 == 0x1e270000: s[rd] = struct.unpack('<f', struct.pack('<I', x[rn] & 0xffffffff))[0]   # fmov s, w
        else: raise AssertionError(f'{pc:#x}: {w:08x} is not an instruction this evaluator knows')
        pc = nxt
    raise AssertionError('no exit in 200 instructions')


def stub_run(path, call):
    """Assemble a game's frame step stubs at AREA against a recording ctx: (code, {site: (words, why)}, ctx)"""
    m = load(path, 'live'); words, puts = [], {}
    ctx = docs_patches.types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=lambda off, orig: None, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                             state=STATE, render_scale=0, live_scale=0, step_max=0, base=0x100000, others={}, found=None, capabilities=set(), address=lambda off: 0)
    call(m, ctx)
    return b''.join(struct.pack('<I', w) for w in words), puts, ctx


def branch_target(puts, site):
    (w,), why = puts[site]
    assert w & 0xfc000000 == 0x14000000, f'{site:#x}: not a branch'
    d = w & 0x3ffffff; d -= (d & 0x2000000) << 1
    return site + 4 * d, why


def state_mem(p, h, extra=None):
    page = bytearray(0x40); struct.pack_into('<ff', page, 0x10, p, h)
    def mem(a, size):
        if STATE <= a < STATE + 0x40: return bytes(page[a - STATE:a - STATE + size])
        if extra and a in extra: return extra[a]
        return bytes(size)
    return mem


class LiveScaleStubs(unittest.TestCase):
    # (player's Render scale at +0x10 (0: unset), the host's factor at +0x14 (0: none yet), the game's own scale) -> what the 3D views are drawn at
    CASES = [(0, 0, 0.9, 0.9), (1.0, 0, 0.9, 0.9), (0.75, 0, 0.9, 0.75),   # no factor: as before LIVE_SCALE (the game's own, or the player's fixed scale)
             (1.0, 0.85, 0.9, 0.85), (1.0, 0.85, 0.8, 0.8), (0, 0.7, 1.0, 0.7), (1.0, 0.5, 0.5, 0.5),   # at the game's own scale: the lower of it and the factor
             (0.75, 0.85, 0.9, 0.6375), (0.5, 1.0, 0.9, 0.5), (0.75, 0.6667, 1.0, 0.500025),   # under a fixed scale: player x factor (the host floors the product at 0.5)
             (1.0, 1.0, 0.8, 0.8), (0.75, 1.0, 0.9, 0.75)]   # the factor back at 1.0: the game's own scale or the player's, at once

    def test_breath_of_the_wild(self):
        code, puts, ctx = stub_run(REPO / 'dm/games/01007EF00011E000/patches.py', lambda m, c: m.frame_step(c))
        self.assertEqual((ctx.render_scale, ctx.live_scale), (1, 1), 'a render-scale stub that reads +0x14: the fixups table says LIVE_SCALE')
        apply, why = branch_target(puts, 0x1266880); self.assertIn('+0x14', why)
        for p, h, game_scale, want in self.CASES:
            x, sv = [0] * 32, [0.0] * 32; x[20] = 0x7000000; sv[8] = f32(game_scale)
            out = a64(code, apply, x, sv, state_mem(p, h, {0x7000158: struct.pack('<Q', 0xabcdef)}), None)
            self.assertEqual(out, 0x1266884, 'back after the replaced load')
            self.assertEqual(x[8], 0xabcdef, 'the replaced ldr x8,[x20,#0x158] still runs')
            self.assertAlmostEqual(sv[8], f32(want), 6, f'player {p}, factor {h}, the game at {game_scale}: s8 {sv[8]}, want {want}')
        skip, _ = branch_target(puts, 0x126686c)
        for p, h, taken in ((0, 0, False), (1.0, 0, False), (0.75, 0, True), (1.0, 0.85, True), (0, 1.0, True), (1.0, 1.0, True)):
            out = a64(code, skip, [0] * 32, [0.0] * 32, state_mem(p, h), None)
            self.assertEqual(out, 0x1266880 if taken else 0x1266950, f'player {p}, factor {h}, at the skip site (reached only with the dynamic mode off): {"the apply block" if taken else "the original skip"}')

    def test_tears_of_the_kingdom(self):
        view = 0x600000
        def run(m, c):   # the anchored rule's stub (upstream 4448a49e1): the six functions in ctx.base / ctx.others, their sites as 1.4.3's reviewed find returned them
            c.base = 0x200000; c.others = {'frame step': 0x100000, 'game step reader 2': 0x300000, 'menu fade': 0x400000, 'swapchain argument': 0x500000, 'view render size': view}
            c.found = m.MATCH_FRAME_STEP['main'][0]['reviewed'][0]; m.stub(c)
        code, puts, ctx = stub_run(REPO / 'dm/games/0100F2C0115B6000/patches.py', run)
        self.assertEqual((ctx.render_scale, ctx.live_scale), (1, 1), 'a render-scale stub that reads +0x14: the fixups table says LIVE_SCALE')
        size, _ = branch_target(puts, view + 0x9c); dyn, why = branch_target(puts, view + 0x15c); self.assertIn('+0x14', why)
        for p, h, game_scale, want in self.CASES:
            # the size: the extents x the player's scale (main+0xd5cc0, unchanged), then x the multiplier this stub leaves in s6
            x, sv = [0] * 32, [0.0] * 32; sv[2], sv[5], sv[3], sv[4] = 1600.0, 1.0, 896.0, 1.0
            self.assertEqual(a64(code, size, x, sv, state_mem(p, h), None), view + 0xac)
            extent = sv[0]
            x, sv = [0] * 32, [0.0] * 32; x[8] = 0x7000000
            self.assertEqual(a64(code, dyn, x, sv, state_mem(p, h, {0x7000028: struct.pack('<f', game_scale)}), None), view + 0x160)
            self.assertAlmostEqual(extent * sv[6] / 1600.0, f32(want), 5, f'player {p}, factor {h}, the game at {game_scale}: {extent} x {sv[6]}, want {want} of 1600')


class CatherineSixty(unittest.TestCase):
    # Catherine: Full Body (upstream NXNative 8d44bd6ac, NX 18's form): GFD's startup rate and the game's 60 Hz flag follow the target the loader writes at state +0 (0, 30.0 or
    # 60.0): at 60 the rate is 60, the flag 1 and a fixed step of 1 vsync is published at +0x24; at 0 or 30 the original instructions run (Battery Saver keeps the stock 30)
    BASE, GETTER, FLAG = 0x100000, 0x200000, 0x300360

    def assemble(self, others):
        m = load(REPO / 'dm/games/0100BF00112C0000/patches.py', 'catherine'); words, puts, sites = [], {}, []
        ctx = docs_patches.types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=lambda off, orig: sites.append((off, orig)),
                                                 put=lambda off, ws, why: puts.__setitem__(off, (ws, why)), state=STATE, base=self.BASE, others=others,
                                                 address=lambda off: self.FLAG if off == self.GETTER else 0)
        m.MATCH_FRAME_STEP['main'][0]['stub'](ctx)
        return b''.join(struct.pack('<I', w) for w in words), puts, sites

    def test_both_or_neither(self):
        code, puts, _ = self.assemble({'timing getter': None})
        self.assertEqual((code, puts), (b'', {}), 'without the getter nothing is written (the rewriter then leaves no state page)')
        _, puts, sites = self.assemble({'timing getter': self.GETTER})
        self.assertEqual(sorted(puts), [self.BASE + 0x84, self.GETTER + 4])
        self.assertEqual(sites, [(self.BASE + 0x84, 'e80f1f32'), (self.GETTER + 4, '00814d39')], 'the original mov w8,#30 and ldrb w0,[x8,#0x360]')

    def test_target_selects_the_mode(self):
        try:
            from unicorn import Uc, UC_ARCH_ARM64, UC_MODE_ARM  # pyright: ignore[reportMissingImports]   (optional: skipped without it)
            from unicorn.arm64_const import UC_ARM64_REG_PC, UC_ARM64_REG_X0, UC_ARM64_REG_X8, UC_ARM64_REG_NZCV  # pyright: ignore[reportMissingImports]
        except ImportError: self.skipTest('unicorn not installed')
        code, puts, _ = self.assemble({'timing getter': self.GETTER})
        rate, _ = branch_target(puts, self.BASE + 0x84); timing, _ = branch_target(puts, self.GETTER + 4)
        for target, mode in ((0.0, 0), (30.0, 0), (60.0, 1)):
            for game_flag in (0, 1):
                uc = Uc(UC_ARCH_ARM64, UC_MODE_ARM)
                for page in (AREA, STATE, self.BASE, self.GETTER, self.FLAG & ~0xfff): uc.mem_map(page, 0x1000)
                uc.mem_write(AREA, code); uc.mem_write(STATE, struct.pack('<f', target)); uc.mem_write(self.FLAG, bytes([game_flag]))
                uc.reg_write(UC_ARM64_REG_NZCV, 0x60000000); uc.reg_write(UC_ARM64_REG_X8, 0xdead)
                uc.emu_start(rate, self.BASE + 0x88, count=20)
                self.assertEqual(uc.reg_read(UC_ARM64_REG_PC), self.BASE + 0x88)
                self.assertEqual(uc.reg_read(UC_ARM64_REG_X8), 60 if mode else 30, f'target {target}: the startup rate')
                uc.reg_write(UC_ARM64_REG_X8, self.FLAG & ~0xfff)   # the getter's own adrp x8 ran before the site
                uc.emu_start(timing, self.GETTER + 8, count=20)
                self.assertEqual(uc.reg_read(UC_ARM64_REG_PC), self.GETTER + 8, 'back at the getter\'s ret')
                self.assertEqual(uc.reg_read(UC_ARM64_REG_X0), 1 if mode else game_flag, f'target {target}, the game\'s flag {game_flag}')
                self.assertEqual(struct.unpack('<I', uc.mem_read(STATE + 0x24, 4))[0], mode, f'target {target}: the fixed step (+0x24)')
                self.assertEqual(uc.reg_read(UC_ARM64_REG_NZCV), 0x60000000, 'the flags are left alone')


class ExternalRegistry(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, self.tmp)
        self.tools = self.tmp / 'repo/tools'; self.tools.mkdir(parents=True)
        (self.tools / 'sdk_patches.py').write_text('')
        (self.tools / 'engine_patches.py').write_text('')
        self.gid = '0100000000000000'
        self.external = self.tmp / 'profiles'

    def patch_file(self, root, text):
        p = root / self.gid / 'patches.py'; p.parent.mkdir(parents=True, exist_ok=True); p.write_text(text)
        return p

    def registry(self, roots=None):
        ns: dict[str, Any] = dict(__file__=str(self.tools / 'patch_nso.py'), os=os, glob=glob, importlib=importlib)   # exec adds the registry's tables to these globals
        with mock.patch.dict(os.environ, DM_GAMES_DIR=os.pathsep.join(map(str, roots or [self.external]))):
            exec(REGISTRY_CODE, ns)
        return ns['PATCHES'], ns['PATCH_WHERE']

    def test_external_registered_patches_are_loaded(self):
        bid = '5e' * 16
        p = self.patch_file(self.external, f"CUTS = {{'{bid}': []}}\nOBS = {{'{bid}': []}}\nFRAME_STEP = {{'{bid}': lambda ctx: None}}\n")
        tables, where = self.registry()
        for kind in ('CUTS', 'OBS', 'FRAME_STEP'):
            self.assertIn(bid, tables[kind]); self.assertEqual(Path(where[kind, bid]), p)

    def test_shared_rules_merge_by_module(self):
        (self.tools / 'sdk_patches.py').write_text("MATCH_CUTS = {'sdk': ['sdk rule']}\n")
        (self.tools / 'engine_patches.py').write_text("MATCH_CUTS = {'main': ['engine rule'], 'sdk': ['engine sdk rule']}\n")
        tables, _ = self.registry()
        self.assertEqual(tables['SDK_MATCH_CUTS'], {'sdk': ['sdk rule', 'engine sdk rule'], 'main': ['engine rule']})

    def test_repository_patches_under_bracketed_directory(self):
        tools = self.tmp / 'game [0400486024DEC000][v131072]' / 'dm/tools'; tools.mkdir(parents=True)
        for f in ('sdk_patches.py', 'engine_patches.py'): (tools / f).write_text('')
        bid = '6a' * 16
        patch = self.patch_file(tools.parent / 'games', f"FRAME_STEP = {{'{bid}': lambda ctx: None}}\n")
        with mock.patch.object(self, 'tools', tools):
            tables, where = self.registry()
        self.assertIn(bid, tables['FRAME_STEP'])
        self.assertEqual(Path(where['FRAME_STEP', bid]).resolve(), patch.resolve())

    def test_derived_profile_keeps_repository_match_rules(self):
        self.patch_file(self.tools.parent / 'games', "MATCH_CUTS = {'main': ['repository']}\n")
        self.patch_file(self.external, "MATCH_CUTS = {'main': ['external']}\n")
        tables, _ = self.registry()
        self.assertEqual(tables['MATCH_CUTS'][self.gid], {'main': ['repository']})

    def test_frame_step_rules_are_scoped_like_match_rules(self):
        self.patch_file(self.tools.parent / 'games', "MATCH_FRAME_STEP = {'main': ['repository']}\n")
        self.patch_file(self.external, "MATCH_FRAME_STEP = {'main': ['external']}\n")
        tables, _ = self.registry()
        self.assertEqual(tables['MATCH_FRAME_STEP'][self.gid], {'main': ['repository']})

    def test_external_rules_cannot_enroll_a_repository_profile(self):
        (self.tools.parent / 'games' / self.gid).mkdir(parents=True)
        self.patch_file(self.external, "MATCH_CUTS = {'main': ['external']}\n")
        tables, _ = self.registry()
        self.assertNotIn(self.gid, tables['MATCH_CUTS'])

    def test_provisional_profile_can_supply_match_rules(self):
        self.patch_file(self.external, "MATCH_CUTS = {'main': ['external']}\n")
        tables, _ = self.registry()
        self.assertEqual(tables['MATCH_CUTS'][self.gid], {'main': ['external']})

    def test_provisional_rules_follow_the_first_profile(self):
        second = self.tmp / 'second'
        self.patch_file(second, "MATCH_CUTS = {'main': ['second']}\n")
        first = self.patch_file(self.external, "MATCH_CUTS = {'main': ['first']}\n")
        tables, _ = self.registry([self.external, second])
        self.assertEqual(tables['MATCH_CUTS'][self.gid], {'main': ['first']})
        first.unlink()   # a selected profile with no rules must not inherit another directory's rules
        tables, _ = self.registry([self.external, second])
        self.assertNotIn(self.gid, tables['MATCH_CUTS'])

    def test_repeated_roots_do_not_load_a_file_twice(self):
        self.patch_file(self.external, "CUTS = {'" + '5e' * 16 + "': []}\n")
        alias = self.tmp / 'alias'; alias.symlink_to(self.external, target_is_directory=True)
        tables, _ = self.registry([self.external, self.external, alias])
        self.assertEqual(len(tables['CUTS']), 1)

    def test_distinct_files_cannot_claim_the_same_build(self):
        text = "CUTS = {'" + '5e' * 16 + "': []}\n"
        self.patch_file(self.tools.parent / 'games', text)
        self.patch_file(self.external, text)
        with self.assertRaisesRegex(AssertionError, 'in both'):
            self.registry()


class RewriteKey(unittest.TestCase):
    def test_patch_files_of_the_games_builds(self):
        spec = importlib.util.spec_from_file_location('build_ipa_from_nsp', REPO / 'scripts/build_ipa_from_nsp.py')
        nsp = importlib.util.module_from_spec(spec); spec.loader.exec_module(nsp)
        tmp = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, tmp)
        gid = '0100ECD018EBE000'   # Paper Mario: The Thousand-Year Door: a main in its own patches.py, an sdk build in sdk_patches.py
        for bid, m in builds_of(gid).items():
            if m in ('main', 'sdk'): (tmp / m).write_bytes(b'NSO0' + bytes(0x3c) + bytes.fromhex(bid))
        got = nsp.patch_files(REPO, tmp, ['main', 'sdk'])
        self.assertEqual(got, [REPO / 'dm/tools/sdk_patches.py', REPO / 'dm/tools/engine_patches.py', REPO / 'dm/games' / gid / 'patches.py'])
        (tmp / 'main').write_bytes(b'NSO0' + bytes(0x3c) + bytes(16)); (tmp / 'sdk').write_bytes(b'NSO0' + bytes(0x3c) + bytes(16))
        sdk_wide = [REPO / 'dm/tools/sdk_patches.py', REPO / 'dm/tools/engine_patches.py']   # their SDK-wide and engine-wide MATCH_CUTS apply to any build, so they always count
        self.assertEqual(nsp.patch_files(REPO, tmp, ['main', 'sdk']), sdk_wide)   # an unregistered build: no game's patch file counts
        self.assertEqual(nsp.patch_files(REPO, tmp, ['main', 'sdk'], gid), sdk_wide + [REPO / 'dm/games' / gid / 'patches.py'])
        g = game.load(gid)
        self.assertNotIn(REPO / 'dm/games' / gid / 'patches.py', nsp.profile_files(g))   # only the rewrite step reads it

    def test_patch_files_of_a_provisional_profile(self):
        spec = importlib.util.spec_from_file_location('build_ipa_from_nsp', REPO / 'scripts/build_ipa_from_nsp.py')
        nsp = importlib.util.module_from_spec(spec); spec.loader.exec_module(nsp)
        tmp = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, tmp)
        bid = '5e' * 16   # a build that no repository profile knows
        (tmp / 'exe').mkdir(); (tmp / 'exe/main').write_bytes(b'NSO0' + bytes(0x3c) + bytes.fromhex(bid))
        mine, other = tmp / 'profiles/0100000000000000/patches.py', tmp / 'profiles/0100000000000001/patches.py'
        for f, text in ((mine, f"CUTS = {{'{bid}': []}}\n"), (other, "CUTS = {'" + '6f' * 16 + "': []}\n")):
            f.parent.mkdir(parents=True); f.write_text(text)
        sdk_wide = [REPO / 'dm/tools/sdk_patches.py', REPO / 'dm/tools/engine_patches.py']
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': str(tmp / 'profiles')}):
            self.assertEqual(nsp.patch_files(REPO, tmp / 'exe', ['main']), sdk_wide + [mine])   # of the games' files, only the one that names the module's build
            self.assertEqual(nsp.patch_files(REPO, tmp / 'exe', ['main'], '0100000000000001'), sdk_wide + [mine, other])   # the selected game's file counts for any build
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': ''}):
            self.assertEqual(nsp.patch_files(REPO, tmp / 'exe', ['main']), sdk_wide)
        with mock.patch.dict(os.environ, {'DM_GAMES_DIR': os.pathsep.join([str(tmp / 'profiles')] * 2)}):
            self.assertEqual(nsp.patch_files(REPO, tmp / 'exe', ['main']), sdk_wide + [mine])


class AtelierLydieSuelleLocator(unittest.TestCase):
    def test_atelier_lydie_suelle_boot_sysload_hold_locator(self):
        import struct, types
        import engine_patches
        rule, = [r for r in engine_patches.MATCH_CUTS['main'] if r.get('name') == engine_patches._boot_sysload_hold]
        self.assertTrue(callable(rule.get('locate')))

        def make_mod(include_cbnz=True, duplicate=False):
            img = bytearray(0x400)
            seq = [
                0x710f9c1f,               # cmp w0, #0x3e7
                0x54000041,               # b.ne +8
                0xbd403660,               # ldr s0, [x19, #0x34]
                0x1e2e1001,               # fmov s1, #1.0
                0x1e212000,               # fcmp s0, s1
                0x540000a5,               # b.pl +20
                0x90000008,               # adrp x8, #0
                0xf9400108,               # ldr x8, [x8, #0]
                0x39400108,               # ldrb w8, [x8]
                0x35000108 if include_cbnz else 0xd503201f,  # cbnz w8, +32 (or nop)
                0xf9402260,               # ldr x0, [x19, #0x40]
                0x52800069,               # mov w9, #3
                0xb9003269,               # str w9, [x19, #0x30]
            ]
            struct.pack_into(f'<{len(seq)}I', img, 0x120, *seq)
            fns = {0x100: 0x200}
            if duplicate:
                struct.pack_into(f'<{len(seq)}I', img, 0x220, *seq)
                fns[0x200] = 0x300
            return types.SimpleNamespace(
                image=bytes(img),
                text_end=len(img),
                functions=fns,
                text=memoryview(bytes(img)).cast('I'),
            )

        start, cuts = rule['locate'](make_mod())
        self.assertEqual(start, 0x100)
        self.assertEqual(cuts, [(0x44, struct.pack('<I', 0x35000108).hex(), '1f2003d5', engine_patches._boot_sysload_hold)])

        from nso_match import MatchError
        with self.assertRaises(MatchError):
            rule['locate'](make_mod(include_cbnz=False))
        with self.assertRaises(MatchError):
            rule['locate'](make_mod(duplicate=True))


class SnowdropAndBF2Locators(unittest.TestCase):
    @staticmethod
    def _synth_module(*, funcs, code_writes=(), ro_writes=(), text_end=0x2000, img_size=0x6000):
        import struct
        from nso_match import Image
        img = bytearray(img_size)
        dyn = text_end + 0x100
        struct.pack_into('<I', img, 4, 0x10)
        img[0x10:0x14] = b'MOD0'
        struct.pack_into('<i', img, 0x14, dyn - 0x10)
        for off, words in code_writes:
            struct.pack_into(f'<{len(words)}I', img, off, *words)
        for off, data in ro_writes:
            img[off:off + len(data)] = data
        mod = Image.__new__(Image)
        mod.image, mod.text_end, mod.functions = bytes(img), text_end, dict(funcs)
        mod.imports, mod.bodies, mod.fingerprints = None, {}, {}
        return mod

    @staticmethod
    def _make_fde_image(fns):
        import struct
        out = bytearray(0x4000)
        struct.pack_into('<I', out, 4, 0x20)
        out[0x20:0x24] = b'MOD0'
        struct.pack_into('<ii', out, 0x30, 0x3000 - 0x20, 0x300c + len(fns) * 8 - 0x20)
        out[0x3000:0x3004] = bytes((1, 0x1b, 3, 0x3b))
        struct.pack_into('<iI', out, 0x3004, 0x3200 - 0x3004, len(fns))
        struct.pack_into('<II', out, 0x3200, 16, 0)
        out[0x3208:0x3211] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
        for i, (s, ws) in enumerate(sorted(fns.items())):
            struct.pack_into('<' + 'I' * len(ws), out, s, *ws)
            fde = 0x3240 + i * 24
            struct.pack_into('<ii', out, 0x300c + i * 8, s - 0x3000, fde - 0x3000)
            struct.pack_into('<IIiI', out, fde, 16, fde + 4 - 0x3200, s - (fde + 8), len(ws) * 4)
        return out

    def _run_stub_ctx(self, rule, base, others, found, img, *, patch_base=0x1800, slot=0x2800):
        import types
        emitted, sites, puts = [], [], []
        ctx = types.SimpleNamespace(
            base=base, others=others, found=found, state=slot,
            render_scale=0, step_max=0, capabilities=set(),
            here=lambda: patch_base + 4 * len(emitted),
            emit=lambda w: emitted.append(w & 0xffffffff),
            site=lambda off, orig: sites.append((off, orig)),
            put=lambda off, words, why: puts.append((off, list(words), why)),
            address=lambda off, lo_off=None: slot,
        )
        rule['stub'](ctx)
        for off, orig in sites:
            want = bytes.fromhex(orig)
            self.assertEqual(bytes(img[off:off + len(want)]), want)
        return emitted, sites, puts

    def test_snowdrop_histogram_clear_barrier_locator(self):
        import types
        import engine_patches as m
        import nso_asm
        from nso_match import MatchError, validate_stub
        rule, = [r for r in m.engine_match_stubs['main'] if r['name'] == 'Snowdrop luminance histogram clear barrier']
        validate_stub(rule)
        locate = rule['locate']
        stub = rule['stub']

        nvn_init_fn, disp_fn, shared_init_fn, comp_fn = 0x100, 0x200, 0x300, 0x500
        str_clr, str_fil, str_buf, str_stg, str_bar, str_disp = 0x2100, 0x2180, 0x2200, 0x2240, 0x2280, 0x22c0
        g_bar, g_disp = 0x3108, 0x3110

        def build(*, ctx_reg=20, disp_reg=8, cbuf_off=0x2828, clear_sh_off=0x18, fill_sh_off=0x20, buf_off=0x28,
                  disp_vt_off=0x250, drop_clear_str=False, clear_has_barrier=False, add_mid_barrier=False,
                  bad_fill_vt=False):
            nvn_init_w = [
                nso_asm.ADRP(1, nvn_init_fn, str_bar),
                0x91000021 | ((str_bar & 0xfff) << 10),
                0xd63f0260,  # blr x19
                nso_asm.ADRP(8, nvn_init_fn + 12, g_bar),
                nso_asm.LDRX(8, 8, (g_bar & 0xfff) // 8),
                0xf9000100,  # str x0, [x8]
                nso_asm.ADRP(1, nvn_init_fn + 24, str_disp),
                0x91000021 | ((str_disp & 0xfff) << 10),
                0xd63f0260,  # blr x19
                nso_asm.ADRP(8, nvn_init_fn + 36, g_disp),
                nso_asm.LDRX(8, 8, (g_disp & 0xfff) // 8),
                0xf9000100,  # str x0, [x8]
                0xd65f03c0,
            ]
            disp_w = [
                0x52800008 | (cbuf_off << 5),   # movz w8, #cbuf_off
                nso_asm.ADDR(19, 0, 8),         # add x19, x0, x8
                nso_asm.ADRP(8, disp_fn + 8, g_disp),
                nso_asm.LDRX(8, 8, (g_disp & 0xfff) // 8),
                nso_asm.LDRX(8, 8),
                0xd63f0100,                     # blr x8
                0xd65f03c0,
            ]
            shared_init_w = [
                nso_asm.ADRP(0, shared_init_fn, str_clr),
                0x91000000 | ((str_clr & 0xfff) << 10),
                0xf9000260 | ((clear_sh_off // 8) << 10),
                nso_asm.ADRP(0, shared_init_fn + 12, str_fil),
                0x91000000 | ((str_fil & 0xfff) << 10),
                0xf9000260 | ((fill_sh_off // 8) << 10),
                nso_asm.ADRP(2, shared_init_fn + 24, str_buf),
                0x91000042 | ((str_buf & 0xfff) << 10),
                0xf9000260 | ((buf_off // 8) << 10),
                0xd65f03c0,
            ]
            comp_w = [
                0xf9400101 | ((clear_sh_off // 8) << 10),
                0xd63f0100,
                0xaa0003e0 | (ctx_reg << 16),
                0x52800021, 0x52800022, 0x52800023,
                nso_asm.LDRX(disp_reg, 8, disp_vt_off // 8),
                0x52800024 if clear_has_barrier else 0x2a1f03e4,
            ]
            clear_off = len(comp_w) * 4
            comp_w.append(nso_asm.BLR(disp_reg))
            comp_w.append(0xf9402e68)
            if add_mid_barrier:
                comp_w.append(nso_asm.ADRP(8, comp_fn + len(comp_w) * 4, g_bar))
                comp_w.append(nso_asm.LDRX(8, 8, (g_bar & 0xfff) // 8))
            comp_w.extend([
                0xf9400102 | ((buf_off // 8) << 10),
                0xf9400101 | ((fill_sh_off // 8) << 10),
                0xd63f0100,
                0xaa0003e0 | (ctx_reg << 16),
                nso_asm.LDRX(disp_reg, 8, ((disp_vt_off + 8) if bad_fill_vt else disp_vt_off) // 8),
            ])
            fill_off = len(comp_w) * 4
            comp_w.extend([
                nso_asm.BLR(disp_reg),
                nso_asm.ADRP(2, comp_fn + (len(comp_w) + 1) * 4, str_stg),
                0x91000042 | ((str_stg & 0xfff) << 10),
                0xd65f03c0,
            ])
            cw = [(nvn_init_fn, nvn_init_w), (disp_fn, disp_w), (shared_init_fn, shared_init_w), (comp_fn, comp_w)]
            funcs = {addr: addr + len(ws) * 4 for addr, ws in cw}
            ro = [
                (str_fil, b'shaders/modules/graphics/postfx/hdr/histogram_compute.mshader\x00'),
                (str_buf, b'Gfx_Histogram/ComputeBuffer\x00'),
                (str_stg, b'Gfx_Histogram/Staging\x00'),
                (str_bar, b'nvnCommandBufferBarrier\x00'),
                (str_disp, b'nvnCommandBufferDispatchCompute\x00'),
            ]
            if not drop_clear_str:
                ro.append((str_clr, b'shaders/modules/graphics/postfx/hdr/histogram_compute_clear.mshader\x00'))
            return self._synth_module(funcs=funcs, code_writes=cw, ro_writes=ro), clear_off, fill_off

        mod1, c1_off, f1_off = build()
        start1, found1 = locate(mod1)
        self.assertEqual(start1, comp_fn)
        self.assertEqual(found1, {
            'clear_call': c1_off, 'fill_call': f1_off, 'ctx_reg': 20, 'disp_reg': 8, 'fill_disp_reg': 8,
            'cbuf_off': 0x2828, 'bar_got': g_bar - comp_fn,
        })

        mod2, c2_off, _ = build(ctx_reg=22, disp_reg=9, cbuf_off=0x2830, clear_sh_off=0x28, fill_sh_off=0x30, buf_off=0x38, disp_vt_off=0x260)
        start2, found2 = locate(mod2)
        self.assertEqual((found2['ctx_reg'], found2['disp_reg'], found2['cbuf_off']), (22, 9, 0x2830))
        emitted, puts = [], []
        area = [0x10000]
        def emit(w):
            emitted.append(w)
            area[0] += 4
        ctx = types.SimpleNamespace(
            here=lambda: area[0], emit=emit, base=start2, others={}, found=found2,
            site=lambda a, orig: None, put=lambda a, ws, why: puts.append((a, ws)),
        )
        stub(ctx)
        self.assertEqual(len(puts), 1)
        self.assertEqual(puts[0][0], start2 + c2_off)
        self.assertEqual(emitted[1], nso_asm.BLR(9))
        self.assertEqual(emitted[2], 0x52800008 | (0x2830 << 5))
        self.assertEqual(emitted[3], nso_asm.ADDR(0, 22, 8))
        self.assertEqual(emitted[4], 0x52800621)

        for label, bad_mod in (
            ('missing_clear_str', build(drop_clear_str=True)[0]),
            ('clear_already_has_barrier', build(clear_has_barrier=True)[0]),
            ('existing_mid_barrier', build(add_mid_barrier=True)[0]),
            ('mismatched_fill_vt', build(bad_fill_vt=True)[0]),
        ):
            with self.subTest(label=label):
                with self.assertRaises(MatchError):
                    locate(bad_mod)

    def test_bf2_simulation_step_locator(self):
        import struct
        import engine_patches
        from nso_asm import ADRP, BL, NOP
        from nso_match import locate_stubs

        rule = engine_patches.bf2_simulation_step
        self.assertTrue(callable(rule.get('locate')))

        def make_img(*, drop_pre=False, drop_sv_set=False, drop_sv_mul=False,
                     drop_em_flag=False, drop_wait_got=False, drop_tora=False):
            pre, sv_set, sv_mul, setter, em_bind, em_fn, wait_fn, tora_fn = (
                0x200, 0x400, 0x500, 0x600, 0x700, 0x800, 0x900, 0xb00
            )
            interval_addr, em_addr = 0x2400, 0x2420
            got0, got1, got_em, tbl_slot = 0x2500, 0x2508, 0x2510, 0x2520
            se_str, tora_str = 0x2600, 0x2620

            pre_ws = [NOP] * (0x150 // 4)
            pre_ws[0:5] = [0x39400028, 0x34000548, 0xbd401400, 0x1e2e1001, 0x1e201820]
            pre_ws[0xac // 4:0xec // 4] = [
                0xbd408c01, 0xbd408000, 0x1e203822,
                ADRP(8, pre + 0xb8, 0x2000), 0xbd403103,
                0x1e20c042, 0x1e232040,
                NOP if drop_pre else 0x5400010d,
                0xbd401400, 0x1e2e1002, 0x1e201840, 0x1e200822,
                0xbd007800, 0x4ea11c20, 0x2d0f8402, 0xaa1f03e8,
            ]
            pre_ws[-1] = 0xd65f03c0

            sv_set_ws = [NOP if drop_sv_set else 0xf9400808, 0xbd1c8500, 0xd65f03c0]
            sv_mul_ws = [NOP if drop_sv_mul else 0xbd5c8660, 0xbd5c8a61, 0x1e210800, 0xd65f03c0]
            set_ws = [
                ADRP(8, setter, got0), 0xf9400108 | ((got0 & 0xfff) // 8 << 10),
                ADRP(9, setter + 8, got1), 0xf9400129 | ((got1 & 0xfff) // 8 << 10),
                0xb940010a, 0xb9000100, 0xb900012a, 0xd65f03c0,
            ]
            em_bind_ws = [
                NOP, NOP, NOP,
                ADRP(8, em_bind + 0xc, got_em), 0xf9400108 | ((got_em & 0xfff) // 8 << 10),
                NOP, 0xf9400100, BL(em_bind + 0x1c, em_fn), 0xd65f03c0,
            ]
            em_fn_ws = [
                NOP, NOP, NOP, NOP,
                NOP if drop_em_flag else 0xb9401e68,
                0x37080088, 0xd65f03c0,
            ]
            wait_ws = [NOP] * (0x90 // 4)
            if not drop_wait_got:
                wait_ws[0] = ADRP(19, wait_fn, got0)
                wait_ws[1] = 0xf9400273 | ((got0 & 0xfff) // 8 << 10)
            wait_ws[20:29] = [
                0xd63f0100, 0x340000b6, 0xbd400261, 0x5e21d821,
                0x1e210800, 0x14000002, 0x1e202800, 0x1e2a0800, 0x1e282000,
            ]
            wait_ws[-1] = 0xd65f03c0

            tora_ws = [
                0xa9bb67fc, NOP, 0xf9407a60, NOP,
                NOP if drop_tora else 0xb9464d08, 0x7100291f, 0xd65f03c0,
            ]

            fns = {
                pre: pre_ws, sv_set: sv_set_ws, sv_mul: sv_mul_ws,
                setter: set_ws, em_bind: em_bind_ws, em_fn: em_fn_ws,
                wait_fn: wait_ws, tora_fn: tora_ws,
            }
            out = self._make_fde_image(fns)
            out[se_str:se_str + 14] = b'setupSceneEnd\x00'
            out[tora_str:tora_str + 18] = b'minigame/tora.bin\x00'
            relas = [
                (got0, 1027, interval_addr),
                (got1, 1027, interval_addr + 4),
                (got_em, 1027, em_addr),
                (tbl_slot, 1027, se_str),
                (tbl_slot + 8, 1027, em_bind),
            ]
            struct.pack_into('<i', out, 0x24, 0x3500 - 0x20)
            struct.pack_into('<qQqQqQ', out, 0x3500, 7, 0x3600, 8, len(relas) * 24, 0, 0)
            for idx, r in enumerate(relas):
                struct.pack_into('<QQq', out, 0x3600 + idx * 24, *r)
            return out

        img = make_img()
        matched = locate_stubs(img, 0x2000, [{k: v for k, v in rule.items() if k != 'fps_required'}], lambda _: None)
        self.assertEqual(len(matched), 1)
        _, base, others, found = matched[0]
        self.assertEqual(base, 0x200)
        self.assertEqual(others, {
            'Monolith interval setter': 0x600,
            'BF2 EventManager binding': 0x700,
            'BF2 SceneView setTimeScale': 0x400,
            'Monolith frame wait': 0x900,
            'BF2 Tiger! Tiger! update': 0xb00,
        })
        _, sites, puts = self._run_stub_ctx(rule, base, others, found, img)
        self.assertEqual(sites, [(0x200, '28004039'), (0x2c8, '0d010054'), (0x400, '080840f9'), (0x954, 'b6000034'), (0xb00, 'fc67bba9')])
        self.assertEqual(len(puts), 5)
        for bad_kw in (
            {'drop_pre': True}, {'drop_sv_set': True}, {'drop_sv_mul': True},
            {'drop_em_flag': True}, {'drop_wait_got': True}, {'drop_tora': True},
        ):
            bad_logs = []
            self.assertEqual(
                locate_stubs(make_img(**bad_kw), 0x2000, [{k: v for k, v in rule.items() if k != 'fps_required'}], bad_logs.append),
                [],
            )
            self.assertTrue(bad_logs and bad_logs[0].startswith('[RED]'), bad_logs)


if __name__ == '__main__':
    unittest.main()


def _synth_module(*, funcs, code_writes=(), ro_writes=(), imports=(), relas=(), text_end=0x2000, img_size=0x6000):
    """Build a minimal synthetic Module with MOD0, DT_JMPREL PLT imports, DT_RELA, code, and rodata."""
    import struct
    img = bytearray(img_size)
    # MOD0 at 0x10 pointing to DT_DYNAMIC at text_end + 0x100
    dyn = text_end + 0x100
    struct.pack_into('<I', img, 4, 0x10)
    img[0x10:0x14] = b'MOD0'
    struct.pack_into('<i', img, 0x14, dyn - 0x10)
    strtab, symtab, jmprel, rela_base, got_base = (
        text_end + 0x200, text_end + 0x600, text_end + 0xa00, text_end + 0xd00, text_end + 0x1000
    )
    for off, words in code_writes:
        struct.pack_into(f'<{len(words)}I', img, off, *words)
    for off, data in ro_writes:
        img[off:off + len(data)] = data
    dyn_entries = []
    if imports:
        dyn_entries.extend([(5, strtab), (6, symtab), (23, jmprel), (2, 24 * len(imports)), (20, 7)])
        s_pos = strtab + 1
        for idx, (plt_pc, sym_name) in enumerate(imports, 1):
            raw = sym_name.encode('ascii') + b'\0'
            img[s_pos:s_pos + len(raw)] = raw
            struct.pack_into('<I', img, symtab + idx * 24, s_pos - strtab)
            s_pos += len(raw)
            got = got_base + idx * 8
            struct.pack_into('<QQq', img, jmprel + (idx - 1) * 24, got, (idx << 32) | 1026, 0)
            imm = ((got & ~0xfff) - (plt_pc & ~0xfff)) >> 12
            lo = (got & 0xfff) // 8
            struct.pack_into('<4I', img, plt_pc,
                             0x90000010 | ((imm & 3) << 29) | (((imm >> 2) & 0x7ffff) << 5),
                             0xf9400211 | (lo << 10),
                             0x91000210 | ((lo * 8) << 10),
                             0xd61f0220)
    if relas:
        dyn_entries.extend([(7, rela_base), (8, 24 * len(relas))])
        for idx, (slot, target) in enumerate(relas):
            struct.pack_into('<QQq', img, rela_base + idx * 24, slot, 1027, target)
    if dyn_entries:
        dyn_entries.append((0, 0))
        for i, (t, v) in enumerate(dyn_entries):
            struct.pack_into('<qQ', img, dyn + i * 16, t, v)
    from nso_match import Image
    mod = Image.__new__(Image)
    mod.image, mod.text_end, mod.functions = bytes(img), text_end, dict(funcs)
    mod.imports, mod.bodies, mod.fingerprints = None, {}, {}
    return mod

class UpstreamPortedPatchTests(unittest.TestCase):
    _make_fde_image = staticmethod(SnowdropAndBF2Locators._make_fde_image)
    def test_sword_shield_scheduler_structural_locator(self):
        # Sword and Shield share one structural fps_60 rule covering the scheduler constructor, both app period setters, the .bseq clock (+0x7a0 in 1.0.0 / +0x7a4 in 1.3.2)
        # and the material float-track evaluator (whole-frame fmov s0, s9 at 60 fps). Every site must fail closed if its anchor or verification check breaks.
        import struct
        from engine_patches import sword_shield_battle_timing, sword_shield_scheduler, sword_shield_ui_and_curves
        from nso_asm import ADRP, LDRX
        from nso_match import resolve

        for gid in ('0100ABF008968000', '01008DB008C2C000'):
            mod = MODS[REPO / f'dm/games/{gid}/patches.py']
            self.assertEqual(mod.MATCH_CUTS['main'], [sword_shield_scheduler, sword_shield_ui_and_curves])
            self.assertEqual([s['name'] for s in mod.MATCH_STUBS['main']], [sword_shield_battle_timing['name'], 'Pokémon Sword and Shield interned path lifetime'])
        self.assertTrue(sword_shield_scheduler['fps_60'])
        self.assertTrue(callable(sword_shield_scheduler.get('locate')))
        self.assertTrue(sword_shield_ui_and_curves['fps_60'])
        self.assertTrue(callable(sword_shield_ui_and_curves.get('locate')))
        self.assertTrue(callable(sword_shield_battle_timing.get('locate')))

        def make_img(*, cnt_off=0x7a4, bad_periods=False, bad_clock_step=False, bad_eval_save=False, split_vtable=False):
            img = bytearray(0x6000)
            te = 0x3000
            struct.pack_into('<I', img, 4, 0x20); img[0x20:0x24] = b'MOD0'
            # Relocated data in [0x3000..0x6000): GOT slots, scheduler vtable, period table, app vtable, ELF dynamic + RELA
            vtable_va = 0x3200
            table_va = 0x3280
            app_vtable_va = 0x3300
            got_vtable = 0x3100
            got_table = 0x3108
            setter_va = 0x200
            store_va = 0x240
            pres_va = 0x280
            upd_va = 0x2a0
            ctor_va = 0x300
            clock_va = 0x600
            eval_va = 0x700

            # Period table
            p0, p1 = (16_666_667, 33_333_334) if not bad_periods else (16_666_667, 16_666_667)
            struct.pack_into('<QQ', img, table_va, p0, p1)

            # Scheduler setter & store
            setter_ws = [ADRP(8, setter_va, got_table), LDRX(8, 8, (got_table & 0xfff) // 8)]
            img[setter_va:setter_va + 8] = struct.pack('<2I', *setter_ws)
            img[setter_va + 8:setter_va + 24] = bytes.fromhex('02d962f8 080040f9 030940f9 60001fd6')
            img[store_va:store_va + 12] = bytes.fromhex('08d0218b 020900f9 c0035fd6')

            # Presentation and update setters (0x18 bytes each)
            img[pres_va:pres_va + 0x18] = struct.pack('<6I', 0xf940a000, 0xf9400008, 0xf9400503, 0x320003e2, 0x2a1f03e1, 0xd61f0060)
            img[upd_va:upd_va + 0x18] = struct.pack('<6I', 0xf940a000, 0xf9400008, 0xf9400503, 0x320003e1, 0x320003e2, 0xd61f0060)

            # Scheduler constructor (0x200 bytes)
            ctor_ws = [0xd503201f] * (0x200 // 4)
            ctor_ws[0x40] = 0x52940ac9   # movz w9, #0xa056
            ctor_ws[0x41] = 0x72a03f89   # movk w9, #0x1fc, lsl #16
            ctor_ws[0x44] = 0xa912267f   # stp xzr, x9, [x19, #0x120]
            ctor_ws[0x45] = 0xa913267f   # stp xzr, x9, [x19, #0x130]
            ctor_ws[0x46] = 0x91046269   # add x9, x19, #0x118
            ctor_ws[0x47] = 0xf900a269   # str x9, [x19, #0x140]
            ctor_ws[0x48] = ADRP(9, ctor_va + 0x48 * 4, got_vtable)
            ctor_ws[0x49] = LDRX(9, 9, (got_vtable & 0xfff) // 8)
            ctor_ws[0x4a] = 0x91004129   # add x9, x9, #0x10
            ctor_ws[-1] = 0xd65f03c0
            img[ctor_va:ctor_va + 0x200] = struct.pack(f'<{len(ctor_ws)}I', *ctor_ws)

            # .bseq sequence clock (0x68 bytes)
            cnt_imm = cnt_off // 4
            clock_ws = [
                0xf943d409, 0xd284c8a8, 0xf2b08448, 0xf2d39c88, 0xf2f97e48, 0xeb08013f, 0x54000221,
                0xf943d809, 0xeb08013f, 0x540001c1,
                0xf943dc09, 0xeb08013f, 0x54000161,
                0xf943e009, 0xeb08013f, 0x54000101,
                0xf943e409, 0xeb08013f, 0x540000a1,
                0xb9400008 | (cnt_imm << 10),
                0x37f80088,                                              # tbnz w8, #31, +0x10 (reset)
                0x11000408 if bad_clock_step else 0x11000908,            # add w8, w8, #2 (or #1)
                0xb9000008 | (cnt_imm << 10),
                0xd65f03c0,
                0xb900001f | (cnt_imm << 10),
                0xd65f03c0,
            ]
            img[clock_va:clock_va + 0x68] = struct.pack(f'<{len(clock_ws)}I', *clock_ws)

            # Material evaluator (0x1e4 bytes)
            eval_ws = [0xd503201f] * (0x1e4 // 4)
            eval_ws[0] = 0xd503201f if bad_eval_save else 0x6dbc23e9       # stp d9, d8, [sp, #-0x40]!
            eval_ws[0x31] = 0x1e25c109                                   # frintz s9, s8
            eval_ws[0x37] = 0x39414288                                   # ldrb w8, [x20, #0x50]
            eval_ws[0x39] = 0x7100011f                                   # cmp w8, #0
            eval_ws[0x3b] = 0x1e290d00                                   # fcsel s0, s8, s9, eq
            eval_ws[0x4e] = 0xd63f0100                                   # blr x8
            eval_ws[0x4f] = 0xbd005680                                   # str s0, [x20, #0x54]
            eval_ws[0x58] = 0x39414288
            eval_ws[0x5a] = 0x7100011f
            eval_ws[0x5c] = 0x1e290d00
            eval_ws[0x6f] = 0xd63f0100
            eval_ws[0x70] = 0x3d801a80                                   # str q0, [x20, #0x60]
            eval_ws[-1] = 0xd65f03c0
            img[eval_va:eval_va + 0x1e4] = struct.pack(f'<{len(eval_ws)}I', *eval_ws)

            # R_AARCH64_RELATIVE (1027) entries for GOT and vtables
            relas = [
                (got_vtable, vtable_va),
                (got_table, table_va),
                (vtable_va + 0x18, setter_va),
                (vtable_va + 0x20, store_va),
                (app_vtable_va, upd_va),
                (app_vtable_va + (0x18 if split_vtable else 8), pres_va),
            ]
            rela_va = 0x3500
            for i, (off, addend) in enumerate(relas):
                struct.pack_into('<QQq', img, rela_va + i * 24, off, 1027, addend)
            dyn_va = 0x3400
            dyn_entries = [(7, rela_va), (8, len(relas) * 24), (9, 24), (0, 0)]
            for i, (tag, val) in enumerate(dyn_entries):
                struct.pack_into('<QQ', img, dyn_va + i * 16, tag, val)

            # Minimal .eh_frame_hdr + CIE + FDEs for all 5 functions + setter/store
            fns = [(setter_va, 0x20), (store_va, 0x10), (pres_va, 0x18), (upd_va, 0x18),
                   (ctor_va, 0x200), (clock_va, 0x68), (eval_va, 0x1e4)]
            eh_hdr, cie_va = 0x3800, 0x3900
            img[eh_hdr:eh_hdr + 4] = bytes((1, 0x1b, 3, 0x3b))
            struct.pack_into('<iI', img, eh_hdr + 4, cie_va - (eh_hdr + 4), len(fns))
            struct.pack_into('<II', img, cie_va, 16, 0)
            img[cie_va + 8:cie_va + 17] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
            for i, (start, size) in enumerate(fns):
                fde = cie_va + 0x40 + i * 0x20
                struct.pack_into('<IIiI', img, fde, 16, (fde + 4) - cie_va, start - (fde + 8), size)
                struct.pack_into('<ii', img, eh_hdr + 12 + i * 8, start - eh_hdr, fde - eh_hdr)
            struct.pack_into('<iiiii', img, 0x24, dyn_va - 0x20, 0, 0, eh_hdr - 0x20, eh_hdr + 12 + len(fns) * 8 - 0x20)
            return img, te

        for cnt_off in (0x7a0, 0x7a4):
            img, te = make_img(cnt_off=cnt_off)
            fps_offs = set()
            # Without the battle/UI functions, the shared scheduler rule must still apply all 5 sites.
            cuts = resolve(img, te, [sword_shield_scheduler, sword_shield_ui_and_curves], report=lambda *_: None, fps_60=fps_offs)
            self.assertEqual(len(cuts), 5)
            self.assertEqual(len(fps_offs), 5)
            by_off = {off: (ob, nb) for off, ob, nb, _ in cuts}
            self.assertEqual(by_off[0x400], ('c90a9452893fa072', '69058a52c91fa072'))
            self.assertEqual(by_off[0x28c], ('e2030032', '02008052'))
            self.assertEqual(by_off[0x2b0], ('e2030032', '02008052'))
            self.assertEqual(by_off[0x654], ('08090011', '08050011'))
            self.assertEqual(by_off[0x700 + 0x3b * 4], ('000d291e', '2041201e'))

        for kwargs in ({'bad_periods': True}, {'bad_clock_step': True}, {'bad_eval_save': True}, {'split_vtable': True}):
            img, te = make_img(**kwargs)
            self.assertEqual(resolve(img, te, [sword_shield_scheduler], report=lambda *_: None), [])

    def test_sword_shield_battle_ui_and_task_structural_locators(self):
        # Verify the structural locators and emitted instructions for SetTextSpeed, SetAutoWait, menu_repeat,
        # all Task curve evaluators (clamped half-tick), battle .bseq reader, all 3 battle UpdateTaskList dispatches,
        # Task::Task padding zeroing, and all 5 w1-ignoring frame-counted battle tasks.
        import struct
        from engine_patches import sword_shield_battle_timing, sword_shield_ui_and_curves
        from nso_asm import ADDI, ADRP, B, BL, CBNZW, LDRX
        from nso_match import locate_stubs, resolve

        def make_img(*, bad_table=False, bad_autowait=False, bad_reader=False, drop_counted=False, drop_utl=False):
            img = bytearray(0x14000)
            te = 0xc000
            struct.pack_into('<I', img, 4, 0x20); img[0x20:0x24] = b'MOD0'
            fns = []
            relas = []
            cur = 0x200

            def add_fn(words):
                nonlocal cur
                start = cur
                img[start:start + len(words) * 4] = struct.pack(f'<{len(words)}I', *words)
                fns.append((start, len(words) * 4))
                cur += (len(words) * 4 + 0xf) & ~0xf
                return start

            # 1. SetSpeed (0x14) + SetAutoWait (0x18) + SetTextSpeed (0xb0) with 6 rodata speed tables
            set_speed = add_fn([0x39027401, 0x39029401, 0x39029002, 0x39029802, 0xd65f03c0])
            autowait = add_fn([
                0x71000c3f, 0x5400008c, 0xb9009001,
                0x39028801 if bad_autowait else 0x39028802,
                0x39028c1f, 0xd65f03c0,
            ])
            tables = [
                (2, 1, 0, 0), (1, 0, 0, 0),
                (2, 2, 2, 255), (1, 1, 1, 255),
                (2, 2, 4, 255), (1, 1, 3, 99 if bad_table else 255),
            ]
            tab_base = 0xc200
            for i, vals in enumerate(tables):
                struct.pack_into('<4I', img, tab_base + i * 0x20, *vals)
            sts_va = cur
            sts_ws = [0xd503201f] * (0xb0 // 4)
            sts_ws[4] = 0x12000048   # and w8, w2, #1
            sts_ws[5] = 0x2a0203f4   # mov w20, w2
            sts_ws[8] = 0x79033808   # strh w8, [x0, #0x19c]
            for i in range(6):
                pc = sts_va + (10 + i * 2) * 4
                tgt = tab_base + i * 0x20
                sts_ws[10 + i * 2] = ADRP(9, pc, tgt)
                sts_ws[11 + i * 2] = ADDI(9, 9, tgt & 0xfff)
            sts_ws[-1] = B(sts_va + 0xac, set_speed)
            sts = add_fn(sts_ws)

            # 2. menu_repeat (0x24)
            mr = add_fn([0xd503201f, 0xd503201f, 0xd2800149, 0xf2c00069, 0xd503201f, 0xa9002408, 0x52800148, 0xb9001008, 0xd65f03c0])

            # 3. tick (0x20) + battle .bseq reader (0xdc) + UpdateTaskList (0x20) + battle_update (0x200)
            tick = add_fn([0x39462008, 0x34000048, 0xd65f03c0, 0xd65f03c0])
            other_fn = add_fn([0xd65f03c0])
            reader_va = cur
            reader_ws = [0xd503201f] * (0xdc // 4)
            reader_ws[0x2e] = BL(reader_va + 0xb8, other_fn if bad_reader else tick)
            reader_ws[0x2f] = 0xf9400e60
            reader_ws[0x30] = 0xa9417bfd
            reader_ws[0x31] = 0xf84207f3
            reader_ws[0x32] = B(reader_va + 0xc8, tick)
            reader_ws[-1] = 0xd65f03c0
            reader = add_fn(reader_ws)

            utl = add_fn([0xd65f03c0])
            upd_va = cur
            upd_ws = [0xd503201f] * (0x200 // 4)
            upd_ws[5] = 0xaa0003f3                                # mov x19, x0 (+0x14)
            upd_ws[6] = BL(upd_va + 0x18, other_fn)
            upd_ws[0x17] = BL(upd_va + 0x5c, reader)
            list_slots = (0x1f, 0x35) if drop_utl else (0x1f, 0x35, 0x75)
            for s in list_slots:
                upd_ws[s] = 0x320003e1                            # mov w1, #1
                upd_ws[s + 1] = 0xaa1403e0                        # mov x0, x20
                upd_ws[s + 2] = BL(upd_va + (s + 2) * 4, utl)
            upd_ws[-1] = 0xd65f03c0
            upd = add_fn(upd_ws)

            # 4. Task::Task (0x48), KillTask (0xc), 20 curve tasks, 1 w1-aware non-curve task, 1 polling task, 5 counted tasks
            tctor = add_fn([0xd503201f] * 5 + [0xf9003e7f, 0xd503201f, 0xd503201f, 0xf806d27f, 0xa9067e7f] + [0xd503201f] * 7 + [0xd65f03c0])
            kill_fn = add_fn([0x52800028, 0x3901d008, 0xd65f03c0])

            got_cur = 0xc400
            vt_cur = 0xc800

            def add_subclass(upd_target):
                nonlocal got_cur, vt_cur
                got_va, vt_va = got_cur, vt_cur
                got_cur += 8; vt_cur += 0x60
                relas.append((got_va, vt_va))
                relas.append((vt_va + 0x48, upd_target))
                c_va = cur
                add_fn([
                    BL(c_va, tctor),
                    ADRP(8, c_va + 4, got_va),
                    LDRX(8, 8, (got_va & 0xfff) // 8),
                    0xd65f03c0,
                ])

            curve_fns = []
            for _ in range(20):
                c_va = cur
                c_fn = add_fn([
                    0x0b010129,          # add w9, w9, w1
                    0x6b09011f,          # cmp w8, w9
                    0xaa0003f3,          # mov x19, x0
                    0x1a89b109,          # csel w9, w8, w9, lt
                    0xb9012809,          # str w9, [x0, #0x128]
                    0x34000088,          # cbz w8, +16
                    0x1e220120,          # scvtf s0, w9 (+0x18)
                    0x1e220101,          # scvtf s1, w8
                    BL(c_va + 0x20, kill_fn),
                    0xd65f03c0,
                ])
                curve_fns.append(c_fn)
                add_subclass(c_fn)

            # w1-aware non-curve task (must NOT be selected as counted)
            w1_aware = add_fn([0x0b010108, B(cur + 4, kill_fn)])
            add_subclass(w1_aware)
            # animation-polling task without add #1 (must NOT be selected as counted)
            poller = add_fn([0xa9be4ff4, B(cur + 4, kill_fn)])
            add_subclass(poller)

            # 5 w1-ignoring frame-counted battle tasks
            counted_w0s = (0xd100c3ff, 0xd10183ff, 0xb9408008, 0x6db82beb, 0x6db82beb)
            counted_fns = []
            for w0 in (counted_w0s[:4] if drop_counted else counted_w0s):
                cf = add_fn([w0, 0x11000508, B(cur + 8, kill_fn)])
                counted_fns.append(cf)
                add_subclass(cf)

            # ELF dynamic + RELA + .eh_frame_hdr
            rela_va = 0xd800
            for i, (off, addend) in enumerate(relas):
                struct.pack_into('<QQq', img, rela_va + i * 24, off, 1027, addend)
            dyn_va = 0xd700
            for i, (tag, val) in enumerate([(7, rela_va), (8, len(relas) * 24), (9, 24), (0, 0)]):
                struct.pack_into('<QQ', img, dyn_va + i * 16, tag, val)

            eh_hdr, cie_va = 0x10000, 0x10400
            img[eh_hdr:eh_hdr + 4] = bytes((1, 0x1b, 3, 0x3b))
            struct.pack_into('<iI', img, eh_hdr + 4, cie_va - (eh_hdr + 4), len(fns))
            struct.pack_into('<II', img, cie_va, 16, 0)
            img[cie_va + 8:cie_va + 17] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
            for i, (start, size) in enumerate(fns):
                fde = cie_va + 0x40 + i * 0x20
                struct.pack_into('<IIiI', img, fde, 16, (fde + 4) - cie_va, start - (fde + 8), size)
                struct.pack_into('<ii', img, eh_hdr + 12 + i * 8, start - eh_hdr, fde - eh_hdr)
            struct.pack_into('<iiiii', img, 0x24, dyn_va - 0x20, 0, 0, eh_hdr - 0x20, eh_hdr + 12 + len(fns) * 8 - 0x20)
            return img, te, {'sts': sts, 'autowait': autowait, 'mr': mr, 'curves': curve_fns,
                             'upd': upd, 'reader': reader, 'tick': tick, 'tctor': tctor, 'counted': counted_fns}

        img, te, info = make_img()
        fps_offs = set()
        cuts = resolve(img, te, [sword_shield_ui_and_curves], report=lambda *_: None, fps_60=fps_offs)
        self.assertEqual(len(cuts), 24)  # SetTextSpeed + SetAutoWait + 2x menu_repeat + 20 curves
        self.assertEqual(len(fps_offs), 24)
        by_off = {off: (ob, nb) for off, ob, nb, _ in cuts}
        self.assertEqual(by_off[info['sts'] + 0x10], ('48000012f403022a', '2800805234008052'))
        self.assertEqual(by_off[info['autowait'] + 0xc][0], '02880239')
        self.assertEqual(struct.unpack('<6I', bytes.fromhex(by_off[info['autowait'] + 0xc][1])),
                         (0x12001c49, 0x0b090129, 0x7103f93f, 0x52801fca, 0x1a898149, 0x39028809))
        self.assertEqual(by_off[info['mr'] + 0x8], ('490180d26900c0f2', '890280d2c900c0f2'))
        self.assertEqual(by_off[info['mr'] + 0x18], ('48018052', '88028052'))
        for cf in info['curves']:
            self.assertEqual(by_off[cf + 0x18][0], '2001221e')
            self.assertEqual(struct.unpack('<5I', bytes.fromhex(by_off[cf + 0x18][1])),
                             (0x6b08013f, 0x7a40b820, 0x0b090129, 0x1a891529, 0x1e02fd20))

        stubs = locate_stubs(img, te, [sword_shield_battle_timing], report=lambda *_: None)
        self.assertEqual(len(stubs), 1)
        rule, base, others, found = stubs[0]
        self.assertEqual(base, info['upd'])
        self.assertEqual(others['reader'], info['reader'])
        self.assertEqual(others['tick'], info['tick'])
        self.assertEqual(others['task_ctor'], info['tctor'])
        self.assertEqual([others[f'counted_{i}'] for i in range(5)], info['counted'])

        # With fps_mode=0 (scheduler rule did not apply), stub emits nothing.
        no_words = []
        ctx0 = types.SimpleNamespace(base=base, others=others, found=found, scratch=0x9000100, fps_mode=0,
                                     here=lambda: 0x800000 + 4 * len(no_words), emit=no_words.append,
                                     site=mock.Mock(), put=mock.Mock())
        rule['stub'](ctx0)
        self.assertEqual(no_words, [])
        ctx0.put.assert_not_called()

        # With fps_mode set, stub emits all 11 sites cleanly.
        words, puts = [], []
        entry = 0x800000
        ctx = types.SimpleNamespace(base=base, others=others, found=found, scratch=0x9000100, fps_mode=0x9000000,
                                    here=lambda: entry + 4 * len(words), emit=words.append,
                                    site=mock.Mock(), put=lambda off, ws, why: puts.append((off, ws, why)))
        rule['stub'](ctx)
        self.assertEqual(len(puts), 11)
        self.assertEqual(puts[0][:2], (info['tctor'] + 0x20, [0xf9003a7f]))
        self.assertEqual(puts[1][0], info['reader'] + 0xb8)
        self.assertEqual(puts[2][0], info['upd'] + 0x14)
        self.assertEqual([p[0] for p in puts[3:6]], [info['upd'] + 0x7c, info['upd'] + 0xd4, info['upd'] + 0x1d4])
        self.assertEqual([p[0] for p in puts[6:]], info['counted'])
        # Reader stub checks TIMING_PAGE (fps_mode) and tail-calls tick at 30 fps or returns at 60 fps.
        self.assertEqual(words[0:5], [
            ADRP(16, entry, 0x9000000), 0x39400210, CBNZW(16, entry + 8, entry + 16),
            B(entry + 12, info['tick']), 0xd65f03c0,
        ])

        # Fail closed when any required invariant breaks.
        for kwargs in ({'bad_table': True}, {'bad_autowait': True}, {'drop_counted': True}):
            bad_img, bad_te, _ = make_img(**kwargs)
            self.assertEqual(resolve(bad_img, bad_te, [sword_shield_ui_and_curves], report=lambda *_: None), [])
        for kwargs in ({'bad_reader': True}, {'drop_utl': True}, {'drop_counted': True}):
            bad_img, bad_te, _ = make_img(**kwargs)
            self.assertEqual(locate_stubs(bad_img, bad_te, [sword_shield_battle_timing], report=lambda *_: None), [])

    def test_unity_2018_threaded_stream_buffer_locator(self):
        import engine_patches
        from nso_asm import NOP
        from nso_match import resolve

        rule, = [r for r in engine_patches.MATCH_CUTS['main'] if 'ThreadedStreamBuffer' in r['name'] and 'locate' in r]
        self.assertTrue(callable(rule.get('locate')))

        def make_img(*, drop_spin=False, drop_tail=False, dup_sleep=False, drop_ws=False):
            fn1 = [NOP, 0x710f9eff if not drop_spin else NOP, NOP, 0x91046268, 0x889ffd19, 0x91020268, 0xb9400108, 0xd65f03c0]
            fn2 = [
                NOP,
                0x91010269, 0x889ffd28, 0x91036268, 0xb9400108, NOP,
                0x91010269, 0x889ffd28, 0x91036268, 0xb9400108, NOP,
                0x91010269, 0x889ffd28, 0x7100069f, 0x54000080, 0xf9400fe8, NOP if drop_tail else 0xb9400108, 0x34000048,
                0xd65f03c0,
            ]
            fn3 = [
                NOP,
                0x91020269, 0x889ffd28, 0x91046268, 0xb9400108, NOP,
                0x91020269, 0x889ffd28, 0x91046268, 0xb9400108, NOP,
                0x91020269, 0x889ffd28, 0x7100069f, 0x54000080, 0xf9400be8, 0xb9400108, 0x34000048,
                0xd65f03c0,
            ]
            fn4 = [NOP, 0x710f9edf, NOP, 0x91036289, 0x889ffd39, 0x91010289, 0xb9400129, 0xd65f03c0]
            fns = {0x200: fn1, 0x300: fn2, 0x500: fn3}
            if not drop_ws:
                fns[0x700] = fn4
            if dup_sleep:
                fns[0x800] = list(fn1)
            return self._make_fde_image(fns)

        cuts = resolve(make_img(), 0x2000, [rule], lambda _: None, red=False)
        self.assertEqual([(c[0], c[1], c[2]) for c in cuts], [
            (0x218, '080140b9', '08fddf88'),
            (0x310, '080140b9', '08fddf88'),
            (0x324, '080140b9', '08fddf88'),
            (0x340, '080140b9', '08fddf88'),
            (0x510, '080140b9', '08fddf88'),
            (0x524, '080140b9', '08fddf88'),
            (0x540, '080140b9', '08fddf88'),
            (0x718, '290140b9', '29fddf88'),
        ])
        for bad_kw in ({'drop_spin': True}, {'drop_tail': True}, {'dup_sleep': True}, {'drop_ws': True}):
            self.assertEqual(resolve(make_img(**bad_kw), 0x2000, [rule], lambda _: None, red=False), [])

        # Unity 2018.1.2f1 (Katamari Damacy REROLL 1.2): other registers, the two stack slots swapped, a spin limit of 1,000 checked further from the store.
        def img_2018_1(**changed):
            fns = {
                0x200: [NOP, 0x710fa33f] + [NOP] * 22 + [0x91046288, 0x889ffd17, 0x91020288, 0xb9400108, 0xd65f03c0],
                0x300: [
                    NOP,
                    0x91010269, 0x889ffd28, 0x91036268, 0xb9400108, NOP,
                    0x91010269, 0x889ffd28, 0x91036268, 0xb9400108, NOP,
                    0x91010269, 0x889ffd28, 0x7100069f, 0x54000080, 0xf9400be8, 0xb9400108, 0x34000048,
                    0xd65f03c0,
                ],
                0x500: [
                    NOP,
                    0x91020269, 0x889ffd28, 0x91046268, 0xb9400108, NOP,
                    0x91020269, 0x889ffd28, 0x91046268, 0xb9400108, NOP,
                    0x91020269, 0x889ffd28, 0x7100069f, 0x54000080, 0xf9400fe8, 0xb9400108, 0x34000048,
                    0xd65f03c0,
                ],
                0x700: [NOP, 0x710fa13f] + [NOP] * 22 + [0x91036269, 0x889ffd37, 0x91010269, 0xb9400129, 0xd65f03c0],
            }
            for at, word in changed.items():
                start = int(at[1:4], 16)
                fns[start][int(at[5:])] = word
            return self._make_fde_image(fns)

        cuts = resolve(img_2018_1(), 0x2000, [rule], lambda _: None, red=False)
        self.assertEqual([(c[0], c[1], c[2]) for c in cuts], [
            (0x26c, '080140b9', '08fddf88'),
            (0x310, '080140b9', '08fddf88'),
            (0x324, '080140b9', '08fddf88'),
            (0x340, '080140b9', '08fddf88'),
            (0x510, '080140b9', '08fddf88'),
            (0x524, '080140b9', '08fddf88'),
            (0x540, '080140b9', '08fddf88'),
            (0x76c, '290140b9', '29fddf88'),
        ])
        for name, bad in (
            ('the store goes to another address', {'f200_25': 0x889ffd37}),
            ('the second address is off another register', {'f200_26': 0x91020268}),
            ('the load reads another address', {'f700_27': 0xb9400109}),
            ('no spin limit', {'f700_1': NOP}),
            ('the tail tests another register', {'f300_17': 0x34000049}),
        ):
            with self.subTest(name=name):
                self.assertEqual(resolve(img_2018_1(**bad), 0x2000, [rule], lambda _: None, red=False), [])

    def test_smo_opening_init_order_locator(self):
        import importlib.util
        import types
        import engine_patches
        import nso_asm
        from nso_match import MatchError, validate_stub

        rule = engine_patches.smo_opening_init_order
        validate_stub(rule)
        for gid in ('0100000000010000', '0400000000010000'):
            spec = importlib.util.spec_from_file_location(
                f'smo_{gid}_patches',
                str(REPO / f'dm/games/{gid}/patches.py'),
            )
            assert spec is not None and spec.loader is not None
            m = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(m)
            self.assertEqual(m.MATCH_STUBS['main'], [rule])
            self.assertEqual(m.BINDING[-1:], engine_patches.smo_opening_init_order_binding)
        locate, stub = rule['locate'], rule['stub']

        def adrp_add(rd, pc, target):
            return [nso_asm.ADRP(rd, pc, target), nso_asm.ADDI(rd, rd, target & 0xfff)]

        def build(
            *,
            this_reg=19,
            seq_off=0x18,
            init_thr_off=0x68,
            done_off=0x1f8,
            thr_done_off=0x18,
            shrink_wrapped_init=True,
            align_is_done_16=False,
            interleave_seq_adrp=False,
            orr_3c_with_mov_x0=False,
            drop_init_str=False,
            drop_done_store=False,
            done_store_base=19,
            done_store_reg=8,
            done_store_val_zero=False,
            done_skip_save_this=False,
            done_bl_before_store=False,
            bad_is_done=False,
            drop_start_after_create=False,
            drop_scene_store=False,
            scene_store_reg=20,
            scene_store_val_zero=False,
            clear_scene_after=False,
        ):
            scene_off = seq_off + 8
            is_first_fn = 0x800
            create_scene_fn = 0x810
            ge_step_fn = 0x820
            demo_ctor_fn = 0x900
            seq_init_fn = 0xa00
            init_sys_fn = 0xb00
            start_fn = 0xc00
            is_done_fn = 0xc30 if align_is_done_16 else 0xc24
            exe_start_fn = 0xd00

            str_demo = 0x5100
            str_init = 0x5120
            str_seq = 0x5140
            got_slot = 0x7080

            demo_w = adrp_add(1, demo_ctor_fn, str_demo) + [0xd65f03c0]
            seq_init_w = (
                adrp_add(10, seq_init_fn, str_init)
                + [
                    nso_asm.ADRP(9, seq_init_fn + 8, got_slot),
                    nso_asm.LDRX(9, 9, (got_slot & 0xfff) // 8),
                    nso_asm.BL(seq_init_fn + 16, demo_ctor_fn),
                    0xd65f03c0,
                ]
            )
            done_val_insn = 0x52800008 if done_store_val_zero else 0x52800028  # mov w8, #0 / #1
            done_store_insn = (
                0xd503201f
                if drop_done_store
                else (0x39000000 | (done_off << 10) | (done_store_base << 5) | done_store_reg)
            )
            if shrink_wrapped_init:
                init_sys_w = [
                    0x39400008 | (done_off << 10),        # ldrb w8, [x0, #done_off]
                    0x34000048,                           # cbz w8, +8 (init_sys_fn + 12)
                    0xd65f03c0,                           # ret
                ]
                if not done_skip_save_this:
                    init_sys_w.append(nso_asm.MOVX(19, 0))
                if done_bl_before_store:
                    init_sys_w.append(nso_asm.BL(init_sys_fn + len(init_sys_w) * 4, is_first_fn))
                init_sys_w.extend([
                    done_val_insn,
                    done_store_insn,
                    0xd65f03c0,
                ])
            else:
                init_sys_w = [
                    0xd503201f,                           # prologue nop
                    nso_asm.MOVX(19, 0),                  # mov x19, x0
                    0x39400268 | (done_off << 10),        # ldrb w8, [x19, #done_off]
                    0x35000068,                           # cbnz w8, +12 (epilogue at +24)
                    done_val_insn,
                    done_store_insn,
                    0xd503201f,                           # epilogue nop
                    0xd65f03c0,                           # ret
                ]
            start_w = [
                0xd503201f, 0xd503201f, 0xd503201f, 0xd503201f,
                0xd63f0100,                           # blr x8
                0x3900027f | (thr_done_off << 10),    # strb wzr, [x19, #thr_done_off]
                0xd503201f, 0xd503201f,
                0xd65f03c0,
            ]
            is_done_w = [
                0x39400000 | (((thr_done_off + 1) if bad_is_done else thr_done_off) << 10),
                0xd65f03c0,
            ]

            exe_w = [
                nso_asm.MOVX(this_reg, 0),
                nso_asm.BL(exe_start_fn + 4, is_first_fn),
                0,  # +8: tbz w0, #0, check_60f
                (0xd2800000 | scene_store_reg) if scene_store_val_zero else 0xd503201f,  # +12: body
                (0xd503201f if drop_scene_store else nso_asm.STRX(scene_store_reg, this_reg, scene_off // 8)),
                *(
                    [nso_asm.STRX(31, this_reg, scene_off // 8)]
                    if clear_scene_after
                    else []
                ),
                0xa9400408 | (((seq_off // 8) & 0x7f) << 15) | (this_reg << 5),  # ldp x8, x1, [xThis, #seq_off]
            ]
            if interleave_seq_adrp:
                adrp_pc = exe_start_fn + len(exe_w) * 4
                exe_w.extend([
                    nso_asm.ADRP(5, adrp_pc, str_seq),
                    0x9a8903e0,  # csel x0, xzr, x9, eq (interleaved)
                    nso_asm.ADDI(5, 5, str_seq & 0xfff),
                ])
            else:
                exe_w.extend(adrp_add(5, exe_start_fn + len(exe_w) * 4, str_seq))
            create_i = len(exe_w)
            exe_w.append(nso_asm.BL(exe_start_fn + create_i * 4, create_scene_fn))
            exe_w.append(nso_asm.LDRX(0, this_reg, init_thr_off // 8))
            start_call_i = len(exe_w)
            exe_w.append(0xd503201f if drop_start_after_create else nso_asm.BL(exe_start_fn + start_call_i * 4, start_fn))
            exe_w.append(0xd503201f)
            check_60f_i = len(exe_w)
            if orr_3c_with_mov_x0:
                exe_w.extend([
                    0x321e0fe1,                            # orr w1, wzr, #0x3c
                    0xaa0003e0 | (this_reg << 16),         # mov x0, xThis
                    nso_asm.BL(exe_start_fn + (check_60f_i + 2) * 4, ge_step_fn),
                    0,                                     # tbz w0, #0, epilogue
                    0xd503201f,
                ])
                tbz_ep_i = check_60f_i + 3
            else:
                exe_w.extend([
                    0x52800781,                            # movz w1, #0x3c
                    nso_asm.BL(exe_start_fn + (check_60f_i + 1) * 4, ge_step_fn),
                    0,                                     # tbz w0, #0, epilogue
                    0xd503201f,
                ])
                tbz_ep_i = check_60f_i + 2
            epilogue_i = len(exe_w)
            exe_w.extend([0xd503201f, 0xd65f0fff])  # retab

            exe_w[2] = 0x36000000 | (((check_60f_i - 2) & 0x3fff) << 5)
            exe_w[tbz_ep_i] = 0x36000000 | (((epilogue_i - tbz_ep_i) & 0x3fff) << 5)

            cw = [
                (is_first_fn, [0xd65f03c0]),
                (create_scene_fn, [0xd65f03c0]),
                (ge_step_fn, [0xd65f03c0]),
                (demo_ctor_fn, demo_w),
                (seq_init_fn, seq_init_w),
                (init_sys_fn, init_sys_w),
                (start_fn, start_w),
                (is_done_fn, is_done_w),
                (exe_start_fn, exe_w),
            ]
            funcs = {addr: addr + len(ws) * 4 for addr, ws in cw}
            ro = [
                (str_demo, b'StartOpeningDemo\x00'),
                (str_seq, b'Sequence=ProductSequence\x00'),
            ]
            if not drop_init_str:
                ro.append((str_init, b'InitSystem\x00'))
            mod = _synth_module(
                funcs=funcs, code_writes=cw, ro_writes=ro,
                relas=[(got_slot, init_sys_fn)], text_end=0x2000, img_size=0x8000,
            )
            return mod, exe_start_fn, init_sys_fn, start_fn, is_done_fn, start_call_i * 4

        # Positive 1: canonical Switch 2 1.4.1 shape.
        mod1, exe1, init1, start1, is_done1, sc1 = build()
        got_fn, found1, others1 = locate(mod1)
        self.assertEqual(got_fn, exe1)
        self.assertEqual(others1, {
            'InitSystem functor': init1,
            'AsyncFunctorThread::start': start1,
            'AsyncFunctorThread::isDone': is_done1,
        })
        self.assertEqual(
            (found1['this_reg'], found1['seq_off'], found1['scene_off'], found1['init_thr_off'], found1['done_off'], found1['thr_done_off']),
            (19, 0x18, 0x20, 0x68, 0x1f8, 0x18),
        )

        # Positive 2: Switch 1 1.0.0/1.4.1 compiler variants (non-shrink-wrapped initSystem, 16-byte aligned isDone,
        # interleaved adrp+add, orr #0x3c + mov x0, xThis) + shifted register/offsets + stub emission check.
        mod2, exe2, _, start2, is_done2, sc2 = build(
            this_reg=22, seq_off=0x28, init_thr_off=0x78, done_off=0x1e8, thr_done_off=0x20,
            shrink_wrapped_init=False, align_is_done_16=True, interleave_seq_adrp=True, orr_3c_with_mov_x0=True,
        )
        got_fn2, found2, others2 = locate(mod2)
        self.assertEqual(got_fn2, exe2)
        self.assertEqual(
            (found2['this_reg'], found2['seq_off'], found2['scene_off'], found2['init_thr_off'], found2['done_off'], found2['thr_done_off']),
            (22, 0x28, 0x30, 0x78, 0x1e8, 0x20),
        )
        emitted, puts = [], []
        area = [0x10000]
        def emit(w):
            emitted.append(w)
            area[0] += 4
        ctx = types.SimpleNamespace(
            here=lambda: area[0], emit=emit, base=got_fn2, others=others2, found=found2,
            site=lambda a, orig: None, put=lambda a, ws, why: puts.append((a, ws)),
        )
        stub(ctx)
        self.assertEqual(len(puts), 2)
        self.assertEqual(puts[0][0], got_fn2 + found2['tbz_delta'])
        self.assertEqual(puts[1], (got_fn2 + sc2, [nso_asm.NOP]))
        self.assertEqual(len(emitted), 17)
        self.assertEqual(emitted[1], nso_asm.LDRX(8, 22, 0x28 // 8))
        self.assertEqual(emitted[2], 0x39400000 | (0x1e8 << 10) | (8 << 5) | 8)
        self.assertEqual(emitted[6], nso_asm.BL(0x10018, start2))
        self.assertEqual(emitted[12], nso_asm.BL(0x10030, is_done2))
        self.assertEqual(emitted[15], 0xd5033bbf)  # dmb ish

        # Positive 3: shrink-wrapped leaf body storing done byte directly through x0 before any call.
        mod3, exe3, _, _, _, _ = build(done_skip_save_this=True, done_store_base=0)
        self.assertEqual(locate(mod3)[0], exe3)

        # Fail-closed cases.
        for label, bad_mod in (
            ('missing_init_str', build(drop_init_str=True)[0]),
            ('missing_done_store', build(drop_done_store=True)[0]),
            ('missing_done_store_non_shrink', build(shrink_wrapped_init=False, drop_done_store=True)[0]),
            ('done_store_wrong_object', build(done_store_base=20)[0]),
            ('done_store_wrong_object_non_shrink', build(shrink_wrapped_init=False, done_store_base=20)[0]),
            ('done_store_cleared_wzr', build(done_store_reg=31)[0]),
            ('done_store_cleared_wzr_wrong_object', build(done_store_base=20, done_store_reg=31)[0]),
            ('done_store_cleared_wzr_non_shrink', build(shrink_wrapped_init=False, done_store_base=20, done_store_reg=31)[0]),
            ('done_store_cleared_mov_zero', build(done_store_val_zero=True)[0]),
            ('done_store_x0_after_call', build(done_skip_save_this=True, done_bl_before_store=True, done_store_base=0)[0]),
            ('mismatched_is_done', build(bad_is_done=True)[0]),
            ('missing_start_call', build(drop_start_after_create=True)[0]),
            ('missing_scene_store', build(drop_scene_store=True)[0]),
            ('null_scene_store_xzr', build(scene_store_reg=31)[0]),
            ('null_scene_store_mov_zero', build(scene_store_val_zero=True)[0]),
            ('scene_store_cleared_after', build(clear_scene_after=True)[0]),
        ):
            with self.subTest(label=label):
                with self.assertRaises(MatchError):
                    locate(bad_mod)


if __name__ == '__main__':
    unittest.main()

