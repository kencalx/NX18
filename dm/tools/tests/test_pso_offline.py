"""The pipeline archive made offline (dm/gfx/tools/pso_offline.py): the pairs as the host reads them, the stamp the host compares (pso_prebuild's pre_stamp), the function list of a
.metallib header, the bases the host's prebuild would make (pre_desc) and those it leaves out, the pipelines script, and the per-architecture reuse of metal-tt's archives.
No game files, Xcode or GPU needed (metal-tt is replaced; temporary files only in a temporary folder)."""
import contextlib
import hashlib
import importlib.util
import io
import json
import os
import re
import types
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
import tracemalloc
from typing import Any
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('pso_offline', REPO / 'dm/gfx/tools/pso_offline.py')
assert spec and spec.loader, 'cannot load dm/gfx/tools/pso_offline.py'
po = importlib.util.module_from_spec(spec); spec.loader.exec_module(po)
CHAIN = '0123456789ab'


def tag(name, data): return name + struct.pack('<H', len(data)) + data


def metallib(funcs, layer=False):   # layer: the layer's name in the library, as a library with a function that writes it holds it
    """A .metallib header as the Metal compiler writes it: the function list (count, then per function its size counting the size field, NAME, ENDT) and the public metadata
    (per function its size not counting the size field, a CNST tag for a function with constants, ENDT); funcs: [(name, has constants)], or (name, (constant name, ...))"""
    fl = struct.pack('<I', len(funcs))
    for name, _ in funcs:
        body = tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0') + b'ENDT'
        fl += struct.pack('<I', 4 + len(body)) + body
    pm = b''
    for _, const in funcs:
        names = const if isinstance(const, tuple) else ('spvLinearTextureAlignmentOverride',) if const else ()
        cnst = struct.pack('<H', len(names)) + b''.join(n.encode() + b'\0\x35' + struct.pack('<H', 216 if n == 'dm_border_off' else 0xffff) + b'\0' for n in names)
        body = (tag(b'CNST', cnst) if names else b'') + b'ENDT'
        pm += struct.pack('<I', len(body)) + body
    fo = 0x58; po_ = fo + len(fl)
    head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, len(fl), po_, len(pm))
    head += b'\0' * (fo - len(head))
    return head + fl + pm + (b'render_target_array_index' if layer else b'') + b'BC\xc0\xde'


class Pairs(unittest.TestCase):
    def test_read_pairs_as_the_host(self):
        text = b'# header\nv1\tf1\n\nv2\tf2\nv1\tf1\nv3\n v4\tf4\nv1\tf1\textra\n'
        self.assertEqual(po.read_pairs(text), [('v1', 'f1'), ('v2', 'f2'), (' v4', 'f4'), ('v1', 'f1')])   # the last: another line, the same pair (plan drops the base twice)

    def test_read_pairs_skips_cover_sections_and_resets_across_files(self):
        text = b'# kind: evidence\nv1\tf1\n# cover: single-stage padding pairs\nv2\tf2\n# kind: evidence\nv3\tf3\n# cover\nv4\tf4\n'
        self.assertEqual(po.read_pairs(text), [('v1', 'f1'), ('v3', 'f3')])
        with tempfile.TemporaryDirectory() as t:
            a, b = Path(t, 'shader_pairs.tsv'), Path(t, 'pso_pairs.tsv')
            a.write_bytes(b'# kind: evidence\nv1\tf1\n# cover: padding\nv2\tf2\n')
            b.write_bytes(b'v3\tf3\n')   # headerless second file must not be hidden by first file's # cover
            self.assertEqual(po.read_pairs_files([a, b]), [('v1', 'f1'), ('v3', 'f3')])

    def test_stamp_matches_the_hosts_format(self):
        text = b'a\tb\n' + b'c\td\n'
        self.assertEqual(po.stamp(CHAIN, False, text), f'chain\t{CHAIN}\ndepth\tnear=-w\npairs\t8\t{hashlib.sha256(text).hexdigest()[:16]}\n')
        self.assertIn('depth\tnear=0\n', po.stamp(CHAIN, True, text))

    def test_pair_text_joins_the_lists_and_skips_a_missing_one(self):
        with tempfile.TemporaryDirectory() as t:
            a, b = Path(t, 'shader_pairs.tsv'), Path(t, 'pso_pairs.tsv')
            a.write_bytes(b'v\tf\n'); self.assertEqual(po.pair_text([a, b]), b'v\tf\n')
            b.write_bytes(b'w\tg\n'); self.assertEqual(po.pair_text([a, b]), b'v\tf\nw\tg\n')

    def test_arch_names(self):
        self.assertEqual(po.arch_name('g18p'), 'applegpu_g18p')
        self.assertEqual(po.arch_name(' applegpu_g17p'), 'applegpu_g17p')


class Functions(unittest.TestCase):
    def test_function_list_and_constants(self):
        with tempfile.TemporaryDirectory() as t:
            p = Path(t, 'x.metallib'); p.write_bytes(metallib([('main0', False), ('main0_z', False), ('fmain', True)]))
            self.assertEqual(po.functions(p), {'main0': False, 'main0_z': False, 'fmain': True})
            p.write_bytes(b'not a library'); self.assertRaises(ValueError, po.functions, p)
            p.write_bytes(metallib([('main0', False)])[:0x60]); self.assertRaises(ValueError, po.functions, p)

    def test_constant_names(self):   # the CNST tag as the Metal compiler writes it (Ocarina of Time's border-off libraries: count 1, "dm_border_off", bool 0x35, index 216, 0)
        with tempfile.TemporaryDirectory() as t:
            p = Path(t, 'x.metallib'); p.write_bytes(metallib([('main0', ('dm_border_off',)), ('main0_u', ('dm_border_off', 'spvLinearTextureAlignmentOverride')), ('vs', False)]))
            self.assertEqual(po.constants(p), {'main0': ('dm_border_off',), 'main0_u': ('dm_border_off', 'spvLinearTextureAlignmentOverride'), 'vs': ()})
            self.assertEqual(po.functions(p), {'main0': True, 'main0_u': True, 'vs': False})
            self.assertEqual(po.HOST_CONSTANTS['dm_border_off'], (216, True))   # dmsh_abi.h DMSH_BORDER_FC, set as nvn_mtl.m pre_fn sets it

    @unittest.skipUnless(shutil.which('xcrun'), 'needs the Metal compiler')
    def test_a_real_library(self):
        src = ('#include <metal_stdlib>\nusing namespace metal;\nconstant bool k [[function_constant(0)]];\nstruct V { float4 p [[position]]; };\n'
               'vertex V vs(uint i [[vertex_id]]) { V o; o.p = float4(i); return o; }\nfragment float4 fs() { return is_function_constant_defined(k) ? 1 : 0; }\n')
        with tempfile.TemporaryDirectory() as t:
            m, air, lib = Path(t, 'a.metal'), Path(t, 'a.air'), Path(t, 'a.metallib'); m.write_text(src)
            r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-c', m, '-o', air], capture_output=True)
            if r.returncode: self.skipTest('no iOS Metal compiler')
            subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metallib', air, '-o', lib], check=True, capture_output=True)
            self.assertEqual(po.functions(lib), {'vs': False, 'fs': True})


class Plan(unittest.TestCase):
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()) / f'b-{CHAIN}'; self.d.mkdir(); self.addCleanup(shutil.rmtree, self.d.parent)

    def shader(self, key, j, libs):   # reflection <key>_b.json and libraries {suffix: funcs or (funcs, layer)}
        (self.d / f'{key}_b.json').write_text(json.dumps(dict({'chain': CHAIN, 'entry': 'main0'}, **j)))
        for suf, f in libs.items():
            funcs, layer = f if isinstance(f, tuple) else (f, False)
            (self.d / f'{key}{suf}.metallib').write_bytes(metallib(funcs, layer))

    def test_fragment_early_tests_keep_both_pair_bases(self):   # upstream NXNative 1a54371cf: a draw with a depth target takes main0_early, one without main0
        self.shader('vs', {}, {'_b': [('main0', False)]})
        self.shader('fs', {'entry_early': 'main0_early'}, {'_b': [('main0', False), ('main0_early', False)]})
        self.shader('fsc', {'entry_early': 'main0_early'}, {'_b': [('main0', False), ('main0_early', True)]})   # constants on the early entry: no base of it
        bases, rest, _ = po.plan(self.d, CHAIN, [('vs', 'fs'), ('vs', 'fsc')], False)
        self.assertEqual(bases, [('vs_b', 'main0', 'fs_b', 'main0'), ('vs_b', 'main0', 'fs_b', 'main0_early'), ('vs_b', 'main0', 'fsc_b', 'main0')])
        self.assertEqual(rest, [])

    def test_bases_rest_and_left_out(self):
        vz = [('main0', False), ('main0_z', False)]
        self.shader('pull', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]}, {'_b': vz, '_bp': vz})
        self.shader('plain', {'entry_z': 'main0_z', 'vertex_inputs': []}, {'_b': vz})
        self.shader('inputs', {'vertex_inputs': [{'location': 0}]}, {'_b': vz})
        self.shader('layer', {'pull': {}, 'layer_out': True}, {'_b': (vz, True), '_bp': (vz, True)})   # main0 writes the layer: no base
        self.shader('other', {'chain': 'fedcba987654'}, {'_b': vz})
        self.shader('nolib', {'pull': {}}, {'_b': vz})   # no _bp
        self.shader('fs', {}, {'_b': [('main0', False)]})
        self.shader('fsc', {}, {'_b': [('main0', True)]})
        self.shader('fsx', {'entry': 'main1'}, {'_b': [('main0', False)]})
        self.shader('fsp', {'raster': {'primitive_id': 1}}, {'_b': [('main0', False)]})   # reads the primitive ID: no base
        self.shader('mesh', {'entry_z': 'main0_z', 'mesh_stage': {'kind': 'ms'}}, {'_b': vz})   # a mesh shader's pair (for its padding): built at the draw, no base
        # Layer entry points of its own (dmsh_entry.py vs_layer_entry): the library names the layer, but main0 writes none (no layer_out). Ocarina of Time's effect vertex shaders, with
        # no stage inputs and so no stand-in, were left out when the layer's name anywhere in the library counted, and compiled at their first draw
        self.shader('layered', {'entry_z': 'main0_z', 'entry_layer': 'main0_l', 'vertex_inputs': []}, {'_b': (vz + [('main0_l', False)], True)})
        pairs = [('pull', 'fs'), ('plain', 'fs'), ('inputs', 'fs'), ('layer', 'fs'), ('other', 'fs'), ('nolib', 'fs'), ('pull', 'fsc'), ('pull', 'fsx'), ('pull', 'gone'), ('pull', 'fs'),
                 ('plain', 'fsp'), ('mesh', 'fs'), ('layered', 'fs')]
        bases, rest, left = po.plan(self.d, CHAIN, pairs, False)
        self.assertEqual(bases, [('pull_bp', 'main0', 'fs_b', 'main0'), ('plain_b', 'main0', 'fs_b', 'main0'), ('layered_b', 'main0', 'fs_b', 'main0')])
        self.assertEqual(rest, [('pull', 'fsc')])
        self.assertEqual(left, {'reflection': 2, 'mesh': 1, 'stage inputs': 1, 'library': 1, 'layer': 1, 'primitive ID': 1, 'entry': 1})
        bases, _, _ = po.plan(self.d, CHAIN, pairs[:2], True)   # near = 0: the entry_z entries
        self.assertEqual(bases, [('pull_bp', 'main0_z', 'fs_b', 'main0'), ('plain_b', 'main0_z', 'fs_b', 'main0')])

    def test_vertex_entry_is_the_name_the_reflection_gives_the_library(self):   # nvn_mtl.m side_entry, as shader_load and pre_desc take it
        own = {'entry': 'main0', 'entry_z': 'main0_z'}
        self.assertEqual([po.vertex_entry(own, z) for z in (False, True)], ['main0', 'main0_z'])   # no pulling library: the shader's own, in <key>_b
        named = dict(own, pull={'entry': 'main0_p', 'entry_z': 'main0_zp', 'slot': 16, 'inputs': [0]})
        self.assertEqual([po.vertex_entry(named, z) for z in (False, True)], ['main0_p', 'main0_zp'])
        for pull in ({}, {'entry': 'main0'}, {'entry': '', 'entry_z': None}, {'entry_z': 7}):   # names none for the depth mode: the shader's own (today's libraries repeat it)
            self.assertEqual(po.vertex_entry(dict(own, pull=pull), True), 'main0_z', pull)
        self.assertEqual(po.vertex_entry(dict(own, pull={'entry_z': 'main0_zp'}), False), 'main0')
        self.assertEqual(po.vertex_entry(dict(own, pull=True), False), 'main0')   # not a pulling library's record
        self.assertEqual(po.vertex_entry({'entry': 'main0', 'pull': {'entry': 'main0_p', 'entry_z': 'main0_zp'}}, True), 'main0_p')   # no near = 0 entry of its own: `entry`, as the host
        self.assertIsNone(po.vertex_entry({}, False))

    def test_a_pulling_library_with_names_of_its_own(self):   # one compile unit holding a shader's entry points and its pulling ones cannot name both main0
        vz = [('main0', False), ('main0_z', False)]
        refl = {'entry_z': 'main0_z', 'vertex_inputs': [{'location': 0}]}
        self.shader('unit', dict(refl, pull={'entry': 'main0_p', 'entry_z': 'main0_zp'}), {'_b': vz, '_bp': [('main0_p', False), ('main0_zp', ('dm_border_off',))]})
        self.shader('own', dict(refl, pull={'entry': 'main0', 'entry_z': 'main0_z'}), {'_b': vz, '_bp': vz})   # as dmsh_pull.variant names them today
        self.shader('stale', dict(refl, pull={'entry': 'main0_p', 'entry_z': 'main0_zp'}), {'_b': vz, '_bp': vz})   # names an entry point its library does not hold: no base
        self.shader('fs', {}, {'_b': [('main0', False)]})
        pairs = [('unit', 'fs'), ('own', 'fs'), ('stale', 'fs')]
        bases, rest, left = po.plan(self.d, CHAIN, pairs, False)
        self.assertEqual(bases, [('unit_bp', 'main0_p', 'fs_b', 'main0'), ('own_bp', 'main0', 'fs_b', 'main0')])
        self.assertEqual((rest, left['entry']), ([], 1))
        bases, rest, left = po.plan(self.d, CHAIN, pairs, True)
        self.assertEqual(bases, [('unit_bp', 'main0_zp', 'fs_b', 'main0'), ('own_bp', 'main0_z', 'fs_b', 'main0')])
        self.assertEqual((rest, left['entry']), ([], 1))
        self.assertEqual(po.cut_entries(self.d, bases), {('unit_bp', 'main0_zp')})   # specialized, and not its library's first function: from a library of its own, under that name

    def test_border_constant_is_specialized_as_the_host_does(self):   # pre_fn: dm_border_off true, every other constant at its default; a pair with another constant stays on the device
        vz = [('main0', False), ('main0_z', False)]
        self.shader('pull', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]}, {'_b': vz, '_bp': [('main0', ('dm_border_off',))]})
        self.shader('fb', {}, {'_b': [('main0', ('dm_border_off',))]})
        self.shader('fbs', {}, {'_b': [('main0', ('dm_border_off', 'spvLinearTextureAlignmentOverride'))]})
        self.shader('fs', {}, {'_b': [('main0', False)]})
        bases, rest, _ = po.plan(self.d, CHAIN, [('pull', 'fb'), ('pull', 'fbs'), ('pull', 'fs')], False)
        self.assertEqual(bases, [('pull_bp', 'main0', 'fb_b', 'main0'), ('pull_bp', 'main0', 'fs_b', 'main0')])
        self.assertEqual(rest, [('pull', 'fbs')])
        j = po.script(self.d, bases)
        spec = j['function_descriptors']['specialized_function_descriptors']
        self.assertEqual([(s['label'], s['function_descriptor']) for s in spec], [('pull_bp.main0.host', 'fnd:pull_bp.main0'), ('fb_b.main0.host', 'fnd:fb_b.main0')])
        self.assertEqual(spec[0]['constant_values'], [{'id_type': 'FunctionConstantIndex', 'id': {'data': 216}, 'value_type': 'ConstantBool', 'value': {'data': True}}])
        p = j['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([(x['vertex_function_descriptor'], x['fragment_function_descriptor']) for x in p],
                         [('fnd:pull_bp.main0.host', 'fnd:fb_b.main0.host'), ('fnd:pull_bp.main0.host', 'fnd:fs_b.main0')])
        self.shader('plain', {}, {'_b': vz})
        self.assertNotIn('specialized_function_descriptors', po.script(self.d, [('plain_b', 'main0', 'fs_b', 'main0')])['function_descriptors'])   # none: the script as before

    def test_pool_mark_twins(self):   # upstream c0fdbda57 part 1: a base whose functions declare dm_pool_mark_off is in the archive with the marks (undefined, as the host's draws that
        # keep them take it: fn_off without FN_OFF_POOL_MARK) and without them (true, FN_OFF_POOL_MARK); a base without the constant once; the constant alone is no reason to leave a pair
        # to the device; a compute pipeline keeps the marks only (dispatch_pso takes no variant)
        self.assertEqual(po.MARK_VALUE, (218, True))   # dmsh_abi.h DMSH_POOL_MARK_FC
        self.assertNotIn('dm_pool_mark_off', po.HOST_CONSTANTS)   # left undefined in the base with the marks
        vz = [('main0', False), ('main0_z', False)]
        self.shader('vn', {'entry_z': 'main0_z', 'vertex_inputs': []}, {'_b': [('main0', ('dm_border_off',)), ('main0_z', False)]})   # no stage inputs: its own library is the draws' base
        self.shader('vp', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]}, {'_b': vz, '_bp': [('main0', ('dm_border_off',))]})
        self.shader('fm', {}, {'_b': [('main0', ('dm_border_off', 'dm_pool_mark_off'))]})   # a pool pixel shader that also has border corrections
        self.shader('fo', {}, {'_b': [('main0', ('dm_pool_mark_off',))]})   # the marks' constant alone
        self.shader('fb', {}, {'_b': [('main0', ('dm_border_off',))]})   # negative control: no marks
        self.shader('fx', {}, {'_b': [('main0', ('dm_pool_mark_off', 'spvLinearTextureAlignmentOverride'))]})   # another constant still goes to the device
        bases, rest, _ = po.plan(self.d, CHAIN, [('vn', 'fm'), ('vn', 'fo'), ('vn', 'fb'), ('vn', 'fx')], False)
        self.assertEqual(bases, [('vn_b', 'main0', 'fm_b', 'main0'), ('vn_b', 'main0', 'fo_b', 'main0'), ('vn_b', 'main0', 'fb_b', 'main0')])
        self.assertEqual(rest, [('vn', 'fx')])
        j = po.script(self.d, bases)
        spec = {x['label']: [(c['id']['data'], c['value']['data']) for c in x['constant_values']] for x in j['function_descriptors']['specialized_function_descriptors']}
        self.assertEqual(spec, {'vn_b.main0.host': [(216, True)], 'fm_b.main0.host': [(216, True)], 'fm_b.main0.host_pm': [(216, True), (218, True)],
                                'fo_b.main0.host': [], 'fo_b.main0.host_pm': [(218, True)], 'fb_b.main0.host': [(216, True)]})   # no host_pm of a function without the constant
        p = j['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([(x['vertex_function_descriptor'], x['fragment_function_descriptor']) for x in p],
                         [('fnd:vn_b.main0.host', 'fnd:fm_b.main0.host'), ('fnd:vn_b.main0.host', 'fnd:fm_b.main0.host_pm'),
                          ('fnd:vn_b.main0.host', 'fnd:fo_b.main0.host'), ('fnd:vn_b.main0.host', 'fnd:fo_b.main0.host_pm'),
                          ('fnd:vn_b.main0.host', 'fnd:fb_b.main0.host')])   # the base without marks once
        self.assertEqual(po.mark_twins(j, bases, []), 2)
        pb, _, _ = po.plan(self.d, CHAIN, [('vp', 'fm')], False)   # a pulling base: only hybrid stand-ins draw with it, and they keep the marks (negative control)
        self.assertEqual(pb, [('vp_bp', 'main0', 'fm_b', 'main0')])
        p1 = po.script(self.d, pb)['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([x['fragment_function_descriptor'] for x in p1], ['fnd:fm_b.main0.host'])
        self.shader('km', {'stage': 'cs'}, {'_b': [('main0', ('dm_border_off', 'dm_pool_mark_off'))]})
        computes, cleft = po.plan_compute(self.d, CHAIN, ['km_b'])
        self.assertEqual((computes, cleft['constants']), ([('km_b', 'main0')], 0))
        c = po.script(self.d, [], computes)
        self.assertEqual([x['compute_function_descriptor'] for x in c['pipeline_descriptors']['compute_pipeline_descriptors']], ['fnd:km_b.main0.host'])   # once, with the marks
        self.assertEqual(po.mark_twins(c, [], computes), 0)

    def test_a_specialized_function_after_the_first_has_a_library_of_its_own(self):   # metal-tt fails on it ("cannot find private metadata at offset '8'"): needs_cut
        both = [('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))]
        self.shader('pull', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]}, {'_b': both, '_bp': both})
        self.shader('fb', {}, {'_b': [('main0', ('dm_border_off',)), ('main0_u', ('dm_border_off',))]})
        self.shader('plainz', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]}, {'_b': both, '_bp': [('main0', False), ('main0_z', False)]})
        bases = [('pull_bp', 'main0_z', 'fb_b', 'main0'), ('pull_bp', 'main0', 'fb_b', 'main0'), ('plainz_bp', 'main0_z', 'fb_b', 'main0')]
        self.assertEqual(po.plan(self.d, CHAIN, [('pull', 'fb'), ('plainz', 'fb')], True)[0], [bases[0], bases[2]])   # near = 0: main0_z, the second function
        j = po.script(self.d, bases)
        d = self.d.resolve()
        self.assertEqual({l['label']: l['path'] for l in j['libraries']}, {'pull_bp@main0_z': str(d / 'pull_bp@main0_z.metallib'), 'fb_b': str(d / 'fb_b.metallib'),
                                                                          'pull_bp': str(d / 'pull_bp.metallib'), 'plainz_bp': str(d / 'plainz_bp.metallib')})
        fns = {f['label']: f['library'] for f in j['function_descriptors']['library_function_descriptors']}
        self.assertEqual(fns, {'pull_bp.main0_z': 'lib:pull_bp@main0_z', 'fb_b.main0': 'lib:fb_b', 'pull_bp.main0': 'lib:pull_bp', 'plainz_bp.main0_z': 'lib:plainz_bp'})   # the first function, and one unspecialized, stay
        self.assertEqual([s['label'] for s in j['function_descriptors']['specialized_function_descriptors']], ['pull_bp.main0_z.host', 'fb_b.main0.host', 'pull_bp.main0.host'])
        self.assertEqual(po.cut_entries(self.d, bases), {('pull_bp', 'main0_z')})
        self.assertFalse(po.needs_cut({}, 'main0')); self.assertFalse(po.needs_cut({'main0': ('dm_border_off',)}, 'main0'))
        self.assertTrue(po.needs_cut({'main0': (), 'main0_u': ('dm_border_off',)}, 'main0_u'))   # the position, whatever the first function declares
        # the archive key names the cut library by its label, not its path: the same for the folder and for real_libraries' copy of it
        cfg = dict(j, libraries=[dict(l, path='/elsewhere/' + l['label'] + '.metallib') for l in j['libraries']])
        self.assertEqual(po.archive_key(j, 'x', 'a', 'ios', '27.3', 't'), po.archive_key(cfg, 'x', 'a', 'ios', '27.3', 't'))

    @unittest.skipUnless(shutil.which('xcrun'), 'needs Xcode and Metal')
    def test_the_cut_library_holds_the_function_alone(self):   # real_libraries writes it, for a library in a folder as for one in an image
        src = '#include <metal_stdlib>\nusing namespace metal;\nconstant bool dm_border_off [[function_constant(216)]];\nstruct V { float4 p [[position]]; };\n' + ''.join(
            'vertex V %s(uint id [[vertex_id]]) { V o; o.p = float4(float(id), 0, is_function_constant_defined(dm_border_off) && dm_border_off ? %d.5 : 1, 1); return o; }\n' % (e, n)
            for n, e in enumerate(('main0', 'main0_z')))
        (self.d / 'v.metal').write_text(src)
        r = subprocess.run(['xcrun', '-sdk', 'macosx', 'metal', '-c', str(self.d / 'v.metal'), '-o', str(self.d / 'v.air')], capture_output=True, text=True)
        if r.returncode: self.skipTest('no Metal compiler: ' + r.stderr[-200:])
        subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(self.d / 'v.air'), '-o', str(self.d / 'v_bp.metallib')], check=True, capture_output=True)
        self.assertEqual(po.constants(self.d / 'v_bp.metallib'), {'main0': ('dm_border_off',), 'main0_z': ('dm_border_off',)})
        work = self.d.parent / 'work'
        real = po.real_libraries(self.d, [('v_bp', 'main0_z', 'v_bp', 'main0')], work)
        self.assertEqual(real, work / 'libraries')
        self.assertEqual(po.constants(real / 'v_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        self.assertEqual(po.constants(real / 'v_bp.metallib'), {'main0': ('dm_border_off',)})
        self.assertFalse((real / 'v_bp.metallib').is_symlink(), 'a pruned multi-entry library is written out, not linked')
        j = po.rebind_libraries(po.script(self.d, [('v_bp', 'main0_z', 'v_bp', 'main0')]), real)
        self.assertEqual({l['label']: l['path'] for l in j['libraries']}, {'v_bp@main0_z': str((real / 'v_bp@main0_z.metallib').resolve()), 'v_bp': str((real / 'v_bp.metallib').resolve())})
        po.clear_real_libraries(work)
        (self.d / 'one_b.metallib').write_bytes(po.dmsh_side.cut((self.d / 'v_bp.metallib').read_bytes(), {'main0'})[1])
        self.assertEqual(po.real_libraries(self.d, [('one_b', 'main0', 'one_b', 'main0')], work), self.d, 'nothing to cut or prune: the folder as it is')
        for f in self.d.glob('v.*'): f.unlink()
        self.assertTrue(po.shader_lib.pack(str(self.d), say=lambda m: None))   # one-file libraries (shader_lib.py): pruned and cut directly from the image
        real = po.real_libraries(po.shader_lib.view(str(self.d)), [('v_bp', 'main0_z', 'v_bp', 'main0')], work)
        self.assertEqual((po.constants(real / 'v_bp.metallib'), (real / 'v_bp.metallib').is_symlink()), ({'main0': ('dm_border_off',)}, False))
        self.assertEqual(po.constants(real / 'v_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        po.clear_real_libraries(work)

    def test_script(self):
        j = po.script(self.d, [('v_bp', 'main0', 'f_b', 'main0'), ('w_bp', 'main0_z', 'f_b', 'main0')])
        self.assertEqual([l['label'] for l in j['libraries']], ['v_bp', 'f_b', 'w_bp'])
        self.assertEqual(j['libraries'][0]['path'], str(self.d.resolve() / 'v_bp.metallib'))
        fns = j['function_descriptors']['library_function_descriptors']
        self.assertEqual([(f['label'], f['library'], f['name']) for f in fns],
                         [('v_bp.main0', 'lib:v_bp', 'main0'), ('f_b.main0', 'lib:f_b', 'main0'), ('w_bp.main0_z', 'lib:w_bp', 'main0_z')])
        p = j['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([(x['vertex_function_descriptor'], x['fragment_function_descriptor']) for x in p],
                         [('fnd:v_bp.main0', 'fnd:f_b.main0'), ('fnd:w_bp.main0_z', 'fnd:f_b.main0')])
        self.assertEqual(set(p[0]), {'vertex_function_descriptor', 'fragment_function_descriptor', 'color_attachments'})   # no vertex descriptor, one sample: the defaults
        self.assertEqual(len(p[0]['color_attachments']), 8)
        self.assertTrue(all(v == 'Unspecialized' for a in p[0]['color_attachments'] for v in a.values()))
        self.assertEqual(len(p[0]['color_attachments'][0]), 9)


class Compute(unittest.TestCase):
    """The compute pipelines: every compute shader of the shader map after the prewarm list's C rows, each from its function alone"""
    d: Path   # Plan.setUp's folder
    setUp, shader = Plan.setUp, Plan.shader
    def test_shaders_from_the_list_then_the_map(self):
        m, l = self.d / 'shader_map.tsv', self.d / 'pso_manifest.tsv'
        m.write_text('package\tindex\tstage\tdm_ctl_sha16\tsource\ncs\t0\tcompute\tc2\tx\nvs\t0\tvertex\tv\tx\ncs\t1\tcompute\tc1\tx\ncs\t2\tcompute\tc3\tx\n')
        l.write_text('# header\nS\tv_b\t0\nC\tc1_b\nR\t00ff\nC\told_b\nC\tc1_b\n')
        self.assertEqual(po.read_computes([m], [l]), ['c1_b', 'old_b', 'c2_b', 'c3_b'])   # recorded order first, each once; the map's own order after
        self.assertEqual(po.read_computes([m], [self.d / 'none.tsv']), ['c2_b', 'c1_b', 'c3_b'])   # a provisional profile: no list, the map's alone
        self.assertEqual(po.read_computes([], []), [])

    def test_pipelines_and_left_out(self):
        self.shader('c1', {'stage': 'cs'}, {'_b': [('main0', False)]})
        self.shader('c2', {'stage': 'cs'}, {'_b': [('main0', False)]})
        self.shader('c3', {'stage': 'cs'}, {'_b': [('main0', True)]})   # function constants: the host specializes it, MTLDevice
        self.shader('c4', {'stage': 'cs', 'entry': 'k'}, {'_b': [('main0', False)]})
        self.shader('c5', {'stage': 'cs', 'chain': 'fedcba987654'}, {'_b': [('main0', False)]})
        self.shader('c6', {'stage': 'cs'}, {})
        self.shader('v', {'stage': 'vs'}, {'_b': [('main0', False)]})
        keys = ['c1_b', 'c2_b', 'c3_b', 'c4_b', 'c5_b', 'c6_b', 'v_b', 'gone_b', 'c1_b']
        pipes, left = po.plan_compute(self.d, CHAIN, keys)
        self.assertEqual(pipes, [('c1_b', 'main0'), ('c2_b', 'main0')])   # each once
        self.assertEqual(left, {'reflection': 3, 'library': 1, 'entry': 1, 'constants': 1})

    def test_border_constant_kernel_is_specialized(self):   # the border corrections' constant alone: specialized as cps_new looks up the common dispatch's pipeline (cps_new_b)
        self.shader('kb', {'stage': 'cs'}, {'_b': [('main0', ('dm_border_off',))]})
        self.shader('kbs', {'stage': 'cs'}, {'_b': [('main0', ('dm_border_off', 'spvLinearTextureAlignmentOverride'))]})
        pipes, left = po.plan_compute(self.d, CHAIN, ['kb_b', 'kbs_b'])
        self.assertEqual(pipes, [('kb_b', 'main0')]); self.assertEqual(left['constants'], 1)
        j = po.script(self.d, [], pipes)
        self.assertEqual(j['pipeline_descriptors']['compute_pipeline_descriptors'], [{'compute_function_descriptor': 'fnd:kb_b.main0.host'}])
        self.assertEqual(j['function_descriptors']['specialized_function_descriptors'][0]['constant_values'][0]['id'], {'data': 216})

    def test_pipelines_from_a_library_image(self):   # one-file libraries (b-<chain>.img, shader_lib.py), as dmsh_build.py writes them: read in place, as plan reads the bases
        self.shader('c1', {'stage': 'cs'}, {'_b': [('main0', False)]})
        self.shader('c3', {'stage': 'cs'}, {'_b': [('main0', True)]})
        self.assertTrue(po.shader_lib.pack(str(self.d), say=lambda m: None)); self.assertFalse(self.d.exists())
        pipes, left = po.plan_compute(po.shader_lib.view(str(self.d)), CHAIN, ['c1_b', 'c3_b'])
        self.assertEqual(pipes, [('c1_b', 'main0')])
        self.assertEqual(left, {'reflection': 0, 'library': 0, 'entry': 0, 'constants': 1})

    def test_script(self):
        j = po.script(self.d, [('v_bp', 'main0', 'f_b', 'main0')], [('c_b', 'main0'), ('d_b', 'main0')])
        self.assertEqual([l['label'] for l in j['libraries']], ['v_bp', 'f_b', 'c_b', 'd_b'])
        self.assertEqual(j['pipeline_descriptors']['compute_pipeline_descriptors'],   # the function alone: what the host's lookup names (cps_bundle)
                         [{'compute_function_descriptor': 'fnd:c_b.main0'}, {'compute_function_descriptor': 'fnd:d_b.main0'}])
        self.assertNotIn('compute_pipeline_descriptors', po.script(self.d, [('v_bp', 'main0', 'f_b', 'main0')])['pipeline_descriptors'])   # bases alone: the script as before

    def test_groups(self):
        b, c = [('v', f'e{i}', 'f', 'main0') for i in range(3)], [(f'c{i}_b', 'main0') for i in range(3)]
        self.assertEqual([(n, len(x), len(y)) for n, x, y in po.groups_of(b, c, 2, 2)], [('00001', 2, 0), ('00002', 1, 0), ('c00001', 0, 2), ('c00002', 0, 1)])
        self.assertEqual([(n, len(x), len(y)) for n, x, y in po.groups_of(b, [], 0, 0)], [('00001', 3, 0)])
        self.assertEqual([(n, len(x), len(y)) for n, x, y in po.groups_of([], c, 5, 0)], [('c00001', 0, 3)])


def skey(vs='m_b', fs='p_b', cfmt=(70,), chmask=0xf, blend_en=0, blend=(), samples=1, a2c=0, atest=0, logic=0, dfmt=0, sfmt=0, vs_stage=4, fs_stage=1, merged=0, fz=0, ptr=0, border=0, size=512):
    """An M row's pso_skey hex, laid out as dm/gfx/nvn/nvn_pso_skey.h on arm64 (built here field by field, not with the tool's own offsets); blend: {target: blend_st fields}"""
    k = bytearray(424)
    struct.pack_into('<Q', k, 0, ptr)
    struct.pack_into('<8I', k, 16, *(list(cfmt) + [0] * (8 - len(cfmt))))
    struct.pack_into('<6I', k, 48, dfmt, sfmt, samples, blend_en, chmask, a2c)
    for i, f in dict(blend).items():   # target:3, src_rgb:7, dst_rgb:7, src_a:7, dst_a:7, eq_rgb:3, eq_a:3, adv:6, adv_npm:1, adv_ovl:2, adv_dst_free:1
        v = (f.get('src_rgb', 0) << 3 | f.get('dst_rgb', 0) << 10 | f.get('src_a', 0) << 17 | f.get('dst_a', 0) << 24 | f.get('eq_rgb', 0) << 31 | f.get('eq_a', 0) << 34
             | f.get('adv', 0) << 37 | f.get('adv_npm', 0) << 43 | f.get('adv_ovl', 0) << 44)
        struct.pack_into('<Q', k, 72 + 8 * i, v)
    struct.pack_into('<2I', k, 344, atest, logic)
    struct.pack_into('<I', k, 416, border)
    head = vs.encode().ljust(24, b'\0') + fs.encode().ljust(24, b'\0') + bytes((vs_stage, fs_stage if fs else 0, merged, fz)) + bytes(36)
    return (head + bytes(k)).hex()[:2 * size]


SA, ISA, ONE, ZERO, ADD = 5, 6, 2, 1, 1
OVER = {'src_rgb': SA, 'dst_rgb': ISA, 'src_a': SA, 'dst_a': ISA, 'eq_rgb': ADD, 'eq_a': ADD}


class Mesh(unittest.TestCase):
    """The task / mesh pipelines of the M rows: the key as the host writes it, the descriptor mtk_desc4 and pso_desc make from it, the rows left to the device, the script"""
    d: Path   # Plan.setUp's folder
    setUp, shader = Plan.setUp, Plan.shader

    def shaders(self):
        self.shader('t', {'mesh_stage': {'kind': 'ts', 'threads': 32, 'payload': 20, 'task': True}}, {'_b': [('main0', False)]})
        self.shader('m', {'entry_z': 'main0_z', 'mesh_stage': {'kind': 'ms', 'threads': 64, 'payload': 20, 'task': True}}, {'_b': [('main0', False), ('main0_z', False)]})
        self.shader('n', {'entry_z': 'main0_z', 'entry_object': 'main0_o', 'mesh_stage': {'kind': 'ms', 'threads': 96, 'task': False}},
                    {'_b': [('main0', False), ('main0_z', False), ('main0_o', False)]})
        self.shader('mc', {'mesh_stage': {'kind': 'ms', 'threads': 64, 'task': True}}, {'_b': [('main0', True)]})
        self.shader('p', {'raster': {'colors': [0], 'omap': 7}}, {'_b': [('main0', False)]})
        self.shader('pc', {}, {'_b': [('main0', True)]})
        self.shader('old', {'chain': 'fedcba987654', 'mesh_stage': {'kind': 'ms', 'task': True}}, {'_b': [('main0', False)]})

    def test_rows_of_the_lists(self):
        l = self.d / 'pso_manifest.tsv'
        l.write_text('# list\nS\tm_b\t4\nM\tt_b\tAA\nM\t-\tBB\nM\tt_b\tAA\nM\tt_b\tCC\textra\nC\tc_b\nM\tt_b\tDD\r\n')
        self.assertEqual(po.read_meshes([l, self.d / 'none.tsv']), [('t_b', 'AA'), (None, 'BB'), ('t_b', 'DD\r')])   # recorded order, each once; three columns only; split on \n alone, as warm_parse
        self.assertEqual(po.read_meshes(None), [])

    def test_crlf_rows_give_no_base(self):   # warm_parse splits on \n alone: a row ending in \r has a key one character too long, which the host refuses (pso_seed refuses such rows too)
        l = self.d / 'pso_manifest.tsv'
        l.write_text(f'M\tt_b\t{skey()}\r\nR\t{rkey()}\r\nR\t{rkey(vs="w_b")}\tnote\r\n')
        self.assertEqual([po.parse_mesh_key(k) for _, k in po.read_meshes([l])], [None])
        keys = po.read_layouts([l])
        self.assertEqual(len(keys), 2); self.assertIsNone(po.parse_render_key(keys[0]))
        self.assertEqual(po.parse_render_key(keys[1])['vs'], 'w_b')   # a third column takes the \r: the key itself is whole, as for the host

    def test_key_as_the_host_writes_it(self):
        k = po.parse_mesh_key(skey(cfmt=(70, 0, 115), chmask=0xfff, blend_en=0b101, blend={0: OVER, 2: dict(OVER, adv=8, adv_npm=1)}, samples=4, a2c=1))
        self.assertEqual((k['vs'], k['fs'], k['cfmt'][:3], k['samples'], k['a2c']), ('m_b', 'p_b', [70, 0, 115], 4, 1))
        self.assertEqual(k['chmask'], 0xf0f)   # the absent target's channels dropped, as pso_key_norm does
        self.assertEqual({x: k['blend'][0][x] for x in OVER}, OVER)
        self.assertEqual((k['blend'][2]['adv'], k['blend'][2]['adv_npm'], k['blend'][2]['adv_ovl']), (8, 1, 0))
        self.assertEqual(k['blend'][1]['src_rgb'], 0)
        self.assertEqual(po.parse_mesh_key(skey(atest=1, border=1, size=512 - 8))['border'], 0)   # a row written before border: it reads as 0
        self.assertEqual(po.parse_mesh_key(skey(border=1))['border'], 1)
        self.assertEqual(po.parse_mesh_key(skey(atest=1, size=512 - 8 - 64))['atest'], 1)   # a row written before attr_hi
        self.assertEqual(po.parse_mesh_key(skey(atest=1, size=512 - 8 - 64 - 8))['atest'], 0)   # and one before atest / logic: those fields read as zero
        self.assertEqual(po.parse_mesh_key(skey(atest=1))['atest'], 1)
        self.assertEqual(po.parse_mesh_key(skey(fs='', cfmt=()))['fs'], '')
        self.assertEqual(po.parse_mesh_key(skey(sfmt=260))['cfmt'][0], 70)   # combined depth / stencil paired (pso_ds_pair)
        for bad in (skey(vs_stage=0), skey(fs_stage=0), skey(merged=1), skey(fz=1), skey(ptr=1), skey(vs=''), skey(dfmt=260, sfmt=253), skey(dfmt=55), skey()[:-2], 'zz' + skey()[2:]):
            self.assertIsNone(po.parse_mesh_key(bad))

    def test_pipelines_and_left_out(self):
        self.shaders()
        rows = [('t_b', skey()), (None, skey(vs='n_b', blend_en=1, blend={0: OVER})), ('t_b', skey(dfmt=252)),   # the third: the same pipeline (no depth format in Metal 4)
                ('t_b', skey(vs='n_b')), (None, skey()), ('p_b', skey()),   # stages that do not fit: a task with a mesh shader of its own object, the reverse, a pixel shader as the task
                ('t_b', skey(fs='', cfmt=())), ('t_b', skey(atest=1)), ('t_b', skey(logic=1)), ('t_b', skey(fs='pc_b')), ('t_b', skey(vs='mc_b')), ('t_b', skey(cfmt=(999,))),
                ('t_b', skey(vs='old_b')), ('gone_b', skey()), ('t_b', 'ff'), ('t_b', skey(fs='nolib_b'))]
        (self.d / 'nolib_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0'}))
        pipes, left = po.plan_mesh(self.d, CHAIN, rows, True)
        self.assertEqual(left, {'key': 1, 'reflection': 2, 'stages': 3, 'library': 1, 'entry': 0, 'constants': 2, 'no pixel shader': 1, 'side library': 2, 'format': 1})
        self.assertEqual(len(pipes), 2)
        a, b = pipes
        self.assertEqual((a.obj, a.mesh, a.frag, a.obj_threads, a.mesh_threads, a.payload, a.samples, a.a2c), (('t_b', 'main0'), ('m_b', 'main0_z'), ('p_b', 'main0'), 32, 64, 32, 1, False))
        self.assertEqual(a.colours[0], ('RGBA8Unorm', 'Red Green Blue', 'Disabled', 'Add', 'Add', 'Zero', 'Zero', 'One', 'One'))   # the output map leaves alpha alone
        self.assertEqual(a.colours[1:], (po.DEFAULT_COLOUR,) * 7)
        self.assertEqual((b.obj, b.mesh, b.obj_threads, b.mesh_threads, b.payload), (('n_b', 'main0_o'), ('n_b', 'main0_z'), 1, 96, 16))   # no task: one thread a block, 16 bytes
        self.assertEqual(b.colours[0], ('RGBA8Unorm', 'Red Green Blue', 'Enabled', 'Add', 'Add', 'OneMinusSourceAlpha', 'OneMinusSourceAlpha', 'SourceAlpha', 'SourceAlpha'))
        self.assertEqual(po.plan_mesh(self.d, CHAIN, rows[:1], False)[0][0].mesh, ('m_b', 'main0'))   # near = -w: the mesh shader's main0

    def test_border_constant_in_rows(self):   # dm_border_off specialized as mtk_desc4 takes it (fn4_of_b); a row that keeps the corrections, or an object entry of the mesh shader's own, stays on the device
        self.shaders()
        self.shader('mb', {'entry_z': 'main0_z', 'mesh_stage': {'kind': 'ms', 'threads': 64, 'task': True}}, {'_b': [('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))]})
        self.shader('nb', {'entry_object': 'main0_o', 'mesh_stage': {'kind': 'ms', 'threads': 96, 'task': False}}, {'_b': [('main0', False), ('main0_o', ('dm_border_off',))]})
        self.shader('pb', {'raster': {'colors': [0]}}, {'_b': [('main0', ('dm_border_off',))]})
        rows = [('t_b', skey(vs='mb_b', fs='pb_b')), ('t_b', skey(vs='mb_b', fs='pb_b', border=1)), ('t_b', skey(fs='pb_b', border=1)), (None, skey(vs='nb_b'))]
        pipes, left = po.plan_mesh(self.d, CHAIN, rows, False)
        self.assertEqual([(p.mesh, p.frag) for p in pipes], [(('mb_b', 'main0'), ('pb_b', 'main0'))]); self.assertEqual(left['constants'], 3)
        j = po.script(self.d, [], pipes)
        m = j['pipeline_descriptors']['mesh_render_pipeline_descriptors'][0]
        self.assertEqual((m['object_function_descriptor'], m['mesh_function_descriptor'], m['fragment_function_descriptor']), ('fnd:t_b.main0', 'fnd:mb_b.main0.host', 'fnd:pb_b.main0.host'))
        self.assertEqual({s['label'] for s in j['function_descriptors']['specialized_function_descriptors']}, {'mb_b.main0.host', 'pb_b.main0.host'})

    def test_a_specialized_entry_z_has_a_library_of_its_own(self):   # needs_cut: a near = 0 mesh shader's main0_z, its library's second function, as a pulling library's
        self.shaders()
        self.shader('mb', {'entry_z': 'main0_z', 'mesh_stage': {'kind': 'ms', 'threads': 64, 'task': True}}, {'_b': [('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))]})
        self.shader('pb', {'raster': {'colors': [0]}}, {'_b': [('main0', ('dm_border_off',))]})
        pipes, _ = po.plan_mesh(self.d, CHAIN, [('t_b', skey(vs='mb_b', fs='pb_b'))], True)
        self.assertEqual([p.mesh for p in pipes], [('mb_b', 'main0_z')])
        self.assertEqual(po.cut_entries(self.d, [], pipes), {('mb_b', 'main0_z')})
        j = po.script(self.d, [], pipes)
        self.assertEqual([l['label'] for l in j['libraries']], ['t_b', 'mb_b@main0_z', 'pb_b'])
        m, = j['pipeline_descriptors']['mesh_render_pipeline_descriptors']
        self.assertEqual(m['mesh_function_descriptor'], 'fnd:mb_b.main0_z.host')
        self.assertIn({'label': 'mb_b.main0_z', 'library': 'lib:mb_b@main0_z', 'name': 'main0_z'}, j['function_descriptors']['library_function_descriptors'])
        self.assertEqual(po.cut_entries(self.d, [], po.plan_mesh(self.d, CHAIN, [('t_b', skey(vs='mb_b', fs='pb_b'))], False)[0]), set())   # near = -w: main0, the first

    def colours(self, fj, funcs, **key):
        return po.mesh_fragment(po.parse_mesh_key(skey(**key)), dict({'entry': 'main0'}, **fj), dict({'main0': False}, **funcs))

    def test_fragment_entry_and_colour_state_as_pso_desc(self):
        u = {'entry_u': 'main0_u', 'entry_d': 'main0_d'}; uf = dict.fromkeys(('main0_u', 'main0_d'), False)
        e, c = self.colours(u, uf, cfmt=(73,), blend_en=1, blend={0: OVER})   # a target of another class than main0 declares: the typed-output entry; an integer target is never blended
        self.assertEqual((e, c[0][:3]), ('main0_u', ('RGBA8Uint', 'All', 'Disabled')))
        self.assertEqual(self.colours(u, uf, cfmt=(70, 73), chmask=0xff)[0], 'main0_u')   # a float and an integer target: the same entry, the pipeline's classes its constants (pso_cls)
        self.assertEqual(self.colours(u, uf, cfmt=(70, 70), chmask=0xff)[0], 'main0')   # every target the class main0 declares
        self.assertEqual(self.colours(dict(u, raster={'colors': [0], 'float_colors': 1, 'uint_colors': 2, 'sint_colors': 0}), uf, cfmt=(70, 73), chmask=0xff)[0], 'main0')   # main0 declares output 1 unsigned
        self.assertEqual(self.colours(dict(u, raster={'colors': [0], 'float_colors': 1, 'uint_colors': 2, 'sint_colors': 0}), uf, cfmt=(70, 70), chmask=0xff)[0], 'main0_u')   # and a float target there the reverse
        self.assertEqual(self.colours(u, {}, cfmt=(73,)), 'entry')   # main0_u in the side library (not the base's): left to the device
        self.assertEqual(self.colours(u, {'main0_u': True}, cfmt=(73,)), 'constants')   # with its function constants: likewise
        self.assertEqual(self.colours({}, {}, cfmt=(73,))[0], 'main0')   # no integer entry: main0
        src1 = dict(OVER, dst_rgb=0x13, dst_a=0x12)
        e, c = self.colours(dict(u, raster={'colors': [0, 1]}), uf, cfmt=(70, 70), chmask=0xff, blend_en=1, blend={0: src1})   # dual-source: its entry, output 1 no colour output
        self.assertEqual((e, c[0][2:], c[1][1:3]), ('main0_d', ('Enabled', 'Add', 'Add', 'Source1Alpha', 'OneMinusSource1Alpha', 'SourceAlpha', 'SourceAlpha'), ('None', 'Disabled')))
        e, c = self.colours({'raster': {'colors': [0, 1]}}, {}, cfmt=(70,), blend_en=1, blend={0: src1})   # no dual-source entry: the second source counts as zero
        self.assertEqual((e, c[0][5:7]), ('main0', ('Zero', 'One')))
        e, c = self.colours({'raster': {'colors': [0]}}, {}, cfmt=(70,), blend_en=1, blend={0: src1})   # output 1 not written: likewise
        self.assertEqual(c[0][5:7], ('Zero', 'One'))
        e, c = self.colours({}, {}, cfmt=(70,), blend_en=1, blend={0: src1})   # outputs unknown: the state as it is
        self.assertEqual(c[0][5:7], ('Source1Alpha', 'OneMinusSource1Alpha'))
        c = self.colours({'raster': {'colors': [1], 'omap': 0xf3}}, {}, cfmt=(70, 70), chmask=0xff, blend_en=3, blend={0: OVER, 1: OVER})[1]
        self.assertEqual((c[0][1:3], c[1][1:3]), (('None', 'Disabled'), ('All', 'Enabled')))   # output 0 not written: no mask, no blending; output 1 its map's channels
        adv = self.colours({}, {}, cfmt=(70,), blend_en=1, blend={0: {'adv': 8, 'eq_rgb': 3, 'eq_a': 3}})[1][0]   # SRC_OVER: One, OneMinusSourceAlpha, Add
        self.assertEqual(adv[3:], ('Add', 'Add', 'OneMinusSourceAlpha', 'OneMinusSourceAlpha', 'One', 'One'))
        npm = self.colours({}, {}, cfmt=(70,), blend_en=1, blend={0: {'adv': 8, 'adv_npm': 1}})[1][0]   # a source not premultiplied: SourceAlpha for colour
        self.assertEqual(npm[8], 'SourceAlpha')
        keep = self.colours({}, {}, cfmt=(70,), blend_en=1, blend={0: dict(OVER, adv=0x15)})[1][0]   # MULTIPLY has no fixed-function form: the state's functions
        self.assertEqual(keep[5:], ('OneMinusSourceAlpha', 'OneMinusSourceAlpha', 'SourceAlpha', 'SourceAlpha'))
        sub = self.colours({}, {}, cfmt=(70,), blend_en=1, blend={0: dict(OVER, eq_rgb=2, eq_a=5, dst_a=0)})[1][0]   # equations; an unset function reads One, as bfac's default
        self.assertEqual(sub[3:6], ('Max', 'Subtract', 'One'))
        self.assertEqual(self.colours({'entry': 'none'}, {}), 'entry')
        self.assertEqual(self.colours(u, {**uf, 'main0_u': True}, cfmt=(73,)), 'constants')
        self.assertEqual(self.colours({}, {}, cfmt=(7,)), 'format')

    def test_fragment_entry_early_tests_as_pso_desc(self):   # entry_early (dmsh_reflect.pool_early_variant): main0's place with a depth or stencil target, no alpha to coverage
        e = {'entry_early': 'main0_early'}; ef = {'main0_early': False}
        self.assertEqual(self.colours(e, ef, dfmt=po.D32)[0], 'main0_early')
        self.assertEqual(self.colours(e, ef, dfmt=po.D32S8, sfmt=po.D32S8)[0], 'main0_early')
        self.assertEqual(self.colours(e, ef)[0], 'main0')   # no depth or stencil target: nothing to reject early
        self.assertEqual(self.colours(e, ef, dfmt=po.D32, a2c=1)[0], 'main0')   # alpha to coverage decides which samples update: late
        self.assertEqual(self.colours(e, {}, dfmt=po.D32)[0], 'main0')   # no such entry in the base library: main0
        self.assertEqual(self.colours({}, {}, dfmt=po.D32)[0], 'main0')   # a shader without one
        u = dict(e, entry_u='main0_u'); uf = dict(ef, main0_u=False)
        self.assertEqual(self.colours(u, uf, cfmt=(73,), dfmt=po.D32)[0], 'main0_u')   # the typed-output entry is not main0: it keeps its own
        k = po.parse_render_key(skey(dfmt=po.D32, atest=1)); self.assertEqual(po.fragment_entry(k, {'entry': 'main0', **e}, {'main0': False, **ef})[0], 'main0')   # the alpha test: late
        k = po.parse_render_key(skey(dfmt=po.D32, logic=1)); self.assertEqual(po.fragment_entry(k, {'entry': 'main0', **e}, {'main0': False, **ef})[0], 'main0')   # a logic operation: late
        k = po.parse_render_key(skey(dfmt=po.D32)); self.assertEqual(po.fragment_entry(k, {'entry': 'main0', **e}, {'main0': False, **ef})[0], 'main0_early')   # an R row as a mesh one
        ero = dict(e, early_read_only=True)
        self.assertEqual(po.fragment_entry(k, {'entry': 'main0', **ero}, {'main0': False, **ef})[0], 'main0')   # early_read_only without the flag stays late
        k_ro = dict(k, early_read_only=1)
        self.assertEqual(po.fragment_entry(k_ro, {'entry': 'main0', **ero}, {'main0': False, **ef})[0], 'main0_early')

    def test_script(self):
        self.shaders()
        pipes, _ = po.plan_mesh(self.d, CHAIN, [('t_b', skey(samples=4, a2c=1))], False)
        j = po.script(self.d, [('v_bp', 'main0', 'p_b', 'main0')], [('c_b', 'main0'), *pipes])
        self.assertEqual([l['label'] for l in j['libraries']], ['v_bp', 'p_b', 'c_b', 't_b', 'm_b'])
        self.assertEqual(len(j['pipeline_descriptors']['compute_pipeline_descriptors']), 1)
        m, = j['pipeline_descriptors']['mesh_render_pipeline_descriptors']
        self.assertEqual({k: v for k, v in m.items() if k != 'color_attachments'},
                         {'object_function_descriptor': 'fnd:t_b.main0', 'mesh_function_descriptor': 'fnd:m_b.main0', 'fragment_function_descriptor': 'fnd:p_b.main0',
                          'max_total_threads_per_object_threadgroup': 32, 'max_total_threads_per_mesh_threadgroup': 64, 'payload_memory_length': 32,
                          'raster_sample_count': 4, 'alpha_to_coverage_state': 'Enabled'})
        self.assertEqual(m['color_attachments'][0], dict(zip(po.COLOUR, ('RGBA8Unorm', 'Red Green Blue', 'Disabled', 'Add', 'Add', 'Zero', 'Zero', 'One', 'One'))))
        self.assertEqual(len(m['color_attachments']), 8)
        self.assertNotIn('mesh_render_pipeline_descriptors', po.script(self.d, [('v_bp', 'main0', 'p_b', 'main0')], [('c_b', 'main0')])['pipeline_descriptors'])   # none: as before
        self.assertEqual(po.library_digest(self.d, [], pipes), po.library_digest(self.d, [], pipes * 2))
        self.assertNotEqual(po.library_digest(self.d, [], pipes), po.library_digest(self.d, [], []))

    def test_groups(self):
        self.shaders()
        pipes, _ = po.plan_mesh(self.d, CHAIN, [('t_b', skey(samples=n)) for n in (1, 2, 4)], False)
        c = [('c_b', 'main0')]
        self.assertEqual([(n, len(x), len(y)) for n, x, y in po.groups_of([], c + pipes, 5, 5, 2)], [('c00001', 0, 1), ('m00001', 0, 2), ('m00002', 0, 1)])
        self.assertEqual([n for n, _, _ in po.groups_of([], pipes + c, 5)], ['c00001', 'm00001'])   # the kinds apart, whatever their order


def rkey(vs='v_b', fs='p_b', attrs=(), streams=(), cfmt=(70,), samples=1, a2c=0, blend_en=0, blend=(), size=512, vs_stage=0, **kw):
    """An R row's pso_skey hex (a vertex shader, stage 0): attrs {NVN attribute: (format, offset, stream)}, streams {stream: (stride, divisor)}, laid out field by field as
    nvn_pso_skey.h on arm64 (va_st: fmt:8, offset:19, stream:5; attr[16] at 136, stream[16] at 200, attr_hi[16] at 352 of the key)"""
    head = bytes.fromhex(skey(vs=vs, fs=fs, cfmt=cfmt, samples=samples, a2c=a2c, blend_en=blend_en, blend=blend, vs_stage=vs_stage, **kw))
    b = bytearray(head)
    for a, (f, off, st) in dict(attrs).items(): struct.pack_into('<I', b, 88 + (136 + 4 * a if a < 16 else 352 + 4 * (a - 16)), f | off << 8 | st << 27)
    for st, (stride, div) in dict(streams).items(): struct.pack_into('<2I', b, 88 + 200 + 8 * st, stride, div)
    return bytes(b).hex()[:2 * size]


class Layout(unittest.TestCase):
    """The layout bases of the R rows: the key as the host writes it, the vertex descriptor and fragment entry pso_desc makes from it (nvn_mtl.m), the rows left to the device, the script"""
    d: Path
    setUp, shader = Plan.setUp, Plan.shader
    F4, F2, H2, U4 = 0x2E, 0x16, 0x11, 0x27   # NVN vertex formats: RGBA32F, RG32F, RG16F, RGBA8UI
    POS = {0: (0x2E, 0, 0)}

    def shaders(self):
        vz = [('main0', False), ('main0_z', False)]
        self.shader('v', {'entry_z': 'main0_z', 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}, {'location': 1, 'msl_type': 'float2'}]}, {'_b': vz})
        self.shader('vi', {'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}, {'location': 1, 'msl_type': 'uint4'}], 'vin': {'shadow': [{'location': 1, 'float': 16, 'sint': 17}]}},
                    {'_b': vz, '_bv': vz})
        self.shader('vn', {'vertex_inputs': [{'location': 1, 'msl_type': 'uint4'}], 'vin': {'shadow': [{'location': 1, 'float': 16}]}}, {'_b': vz})   # no _bv: the CPU conversion
        self.shader('vc', {'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': [('main0', True)]})
        self.shader('vl', {'layer_out': True, 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz})
        self.shader('np', {'vertex_inputs': []}, {'_b': vz})
        self.shader('p', {'raster': {'colors': [0, 1]}, 'entry_u': 'main0_u', 'entry_d': 'main0_d'}, {'_b': [('main0', False), ('main0_u', False), ('main0_d', False)]})
        self.shader('pc', {}, {'_b': [('main0', True)]})
        self.shader('pp', {'raster': {'primitive_id': 1}}, {'_b': [('main0', False)]})

    def test_key_as_the_host_writes_it(self):
        k = po.parse_render_key(rkey(attrs={0: (0x2E, 0, 0), 1: (0x16, 16, 3), 20: (0x11, 4, 2)}, streams={0: (24, 0), 3: (8, 1)}, cfmt=(70, 0), chmask=0xff, blend_en=3))
        self.assertEqual((k['vs'], k['fs'], k['vs_stage'], k['attr'][0], k['attr'][1], k['attr'][20], k['stream'][3]), ('v_b', 'p_b', 0, (0x2E, 0, 0), (0x16, 16, 3), (0x11, 4, 2), (8, 1)))
        self.assertEqual((k['chmask'], k['blend_en']), (0xf, 1))   # pso_key_norm: the absent target's
        self.assertEqual(po.parse_render_key(rkey(attrs={20: (0x11, 4, 2)}, size=512 - 8 - 64))['attr'][20], (0, 0, 0))   # a row from before attr_hi
        self.assertEqual(po.parse_render_key(rkey(border=1, size=512 - 8))['border'], 0)   # a row from before border (0.5's lists): it reads as 0
        self.assertEqual(po.parse_render_key(rkey(border=1))['border'], 1)
        self.assertIsNone(po.parse_render_key(rkey()[:-2]))
        self.assertEqual(po.read_layouts([self.d / 'none.tsv']), [])

    def plan(self, *rows, zero=False):
        return po.plan_layout(self.d, CHAIN, list(rows), zero)

    def one(self, row, **kw):
        bases, left = self.plan(row, **kw)
        self.assertEqual(len(bases), 1, left); return bases[0]

    def test_vertex_descriptor_as_pso_desc(self):
        self.shaders()
        b = self.one(rkey(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)}))
        self.assertEqual((b.vert, b.frag, b.attributes, b.layouts), (('v_b', 'main0'), ('p_b', 'main0'), ((0, 'Float4', 0, 16, ), (1, 'Float2', 16, 16)), ((16, 24, 'PerVertex', 1),)))
        self.assertEqual(self.one(rkey(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)}), zero=True).vert, ('v_b', 'main0_z'))
        b = self.one(rkey(attrs={**self.POS, 1: (self.F2, 0, 1)}, streams={0: (16, 0), 1: (8, 2)}))   # instanced, every second instance
        self.assertEqual(b.layouts, ((16, 16, 'PerVertex', 1), (17, 8, 'PerInstance', 2)))
        b = self.one(rkey(attrs={**self.POS, 1: (0x0A, 0, 14)}, streams={0: (16, 0)}))   # a constant stream (stride 0): stride 4; streams 14 and 15 keep their own slot
        self.assertEqual(b.layouts[0], (14, 4, 'Constant', 0))
        b = self.one(rkey(attrs={**self.POS, 1: (0x57, 16, 0)}, streams={0: (20, 0)}))   # RG8_UI2F into a float input: Metal's fetch converts it (native integer-to-float fetch)
        self.assertEqual((b.attributes[1], b.layouts), ((1, 'UChar2', 16, 16), ((16, 20, 'PerVertex', 1),)))
        b = self.one(rkey(attrs={**self.POS, 1: (0x5B, 0, 1)}, streams={0: (16, 0), 1: (8, 0)}))   # RG32_UI2F: converted on the CPU, its own slot from 1
        self.assertEqual((b.attributes[1], b.layouts[0]), ((1, 'Float4', 0, 1), (1, 16, 'PerVertex', 1)))
        b = self.one(rkey(vs='vi_b', attrs={**self.POS, 1: (0x57, 16, 0)}, streams={0: (20, 0)}))   # RG8_UI2F into a uint input: its float shadow
        self.assertEqual((b.vert, b.attributes), (('vi_bv', 'main0'), ((0, 'Float4', 0, 16), (1, 'UInt4', 0, 30), (16, 'UChar2', 16, 16), (17, 'Int4', 0, 30))))
        b = self.one(rkey(vs='vn_b', attrs={1: (0x57, 0, 0)}, streams={0: (4, 0)}))   # into a uint input with no shadow library: the conversion
        self.assertEqual((b.vert, b.attributes), (('vn_b', 'main0'), ((1, 'UInt4', 0, 1),)))
        b = self.one(rkey(vs='vi_b', attrs={**self.POS, 1: (self.U4, 16, 0)}, streams={0: (20, 0)}))   # an integer input fed its own class: no shadow inputs
        self.assertEqual((b.vert, b.attributes[1]), (('vi_b', 'main0'), (1, 'UChar4', 16, 16)))
        b = self.one(rkey(vs='vi_b', attrs={**self.POS, 1: (self.H2, 16, 0)}, streams={0: (20, 0)}))   # Half2 into a uint input: the float shadow; the others read the zero buffer
        self.assertEqual((b.vert, b.attributes), (('vi_bv', 'main0'), ((0, 'Float4', 0, 16), (1, 'UInt4', 0, 30), (16, 'Half2', 16, 16), (17, 'Int4', 0, 30))))
        self.assertEqual(b.layouts, ((16, 20, 'PerVertex', 1), (30, 32, 'Constant', 0)))
        b = self.one(rkey(vs='vn_b', attrs={1: (self.H2, 0, 0)}, streams={0: (4, 0)}))   # no shadow library: the conversion
        self.assertEqual((b.vert, b.attributes, b.layouts), (('vn_b', 'main0'), ((1, 'UInt4', 0, 1),), ((1, 16, 'PerVertex', 1),)))
        b = self.one(rkey(attrs={1: (self.F2, 0, 0)}, streams={0: (8, 0)}))   # attribute 0 unset: the absent default (0, 0, 0, 1.0) at offset 16 of the zero buffer (upstream ef8b25d2c)
        self.assertEqual(b.attributes[0], (0, 'Float4', 16, 30))
        self.assertEqual(self.one(rkey(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)}, samples=4, a2c=1))[4:], (4, True))

    def test_fragment_entry_and_depth_only(self):
        self.shaders()
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        self.assertEqual(self.one(rkey(cfmt=(73,), **row)).frag, ('p_b', 'main0_u'))
        src1 = dict(OVER, dst_rgb=0x13)
        self.assertEqual(self.one(rkey(blend_en=1, blend={0: src1}, **row)).frag, ('p_b', 'main0_d'))
        self.assertEqual(self.one(rkey(fs='', cfmt=(), **row)).frag, (po.NOP_LIB, po.NOP_ENTRY))
        self.assertEqual(self.plan(rkey(vs='np_b', fs='p_b'))[0][0].attributes, ())   # no stage input: no layout
        self.assertEqual(po.plan_layout(self.d, CHAIN, [rkey(vs='np_b', fs='p_b')], False, [('np_b', 'main0', 'p_b', 'main0')])[0], [])   # the pair base already

    def test_rows_left_out(self):
        self.shaders()
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        rows = [rkey(merged=1, **row), rkey(fz=1, **row), rkey(atest=1, **row), rkey(logic=1, **row), rkey(vs='vc_b', **row), rkey(fs='pc_b', **row), rkey(vs='vl_b', **row),
                rkey(fs='pp_b', **row), rkey(attrs={**self.POS, 1: (0x3F, 16, 0)}, streams={0: (24, 0)}), rkey(attrs={**self.POS, 1: (self.F2, 0, 2)}, streams={0: (16, 0)}),
                rkey(vs='gone_b', **row), 'ff', rkey(**row), rkey(**row)]
        bases, left = self.plan(*rows)
        self.assertEqual(len(bases), 1)   # the last two: one base
        self.assertEqual(left, {'key': 1, 'merged': 1, 'specialized': 1, 'side library': 2, 'reflection': 1, 'mesh': 0, 'layer': 1, 'primitive ID': 1, 'library': 0, 'entry': 0, 'constants': 2,
                                'format': 1, 'stride': 1})

    def test_rows_left_out_as_the_device_leaves_them(self):   # the reasons test_rows_left_out does not reach
        self.shaders()
        vz = [('main0', False), ('main0_z', False)]
        self.shader('old', {'chain': 'fedcba987654', 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz})   # another chain version
        self.shader('ms', {'mesh_stage': {'kind': 'ms', 'task': False}, 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz})
        self.shader('nolib', {'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {})
        self.shader('noentry', {'entry': 'main1', 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz})
        self.shader('vbc', {'vertex_inputs': [{'location': 1, 'msl_type': 'uint4'}], 'vin': {'shadow': [{'location': 1, 'float': 16}]}}, {'_b': vz, '_bv': [('main0', True)]})
        self.shader('bad', {'vertex_inputs': [{'location': 40, 'msl_type': 'float4'}]}, {'_b': vz})   # a location beyond 31: nvn_refl refuses it
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        rows = [rkey(vs='old_b', **row), rkey(vs='ms_b', **row), rkey(vs='nolib_b', **row), rkey(vs='noentry_b', **row), rkey(vs='bad_b', **row), rkey(merged=1, fz=1, **row),
                rkey(vs_stage=1, **row), rkey(fs_stage=0, **row), rkey(vs='', **row), rkey(vs='vbc_b', attrs={1: (self.H2, 0, 0)}, streams={0: (4, 0)})]
        bases, left = self.plan(*rows)
        self.assertEqual(bases, [])
        self.assertEqual({k: v for k, v in left.items() if v}, {'key': 3, 'specialized': 1, 'reflection': 2, 'mesh': 1, 'library': 1, 'entry': 1, 'constants': 1})
        self.assertEqual(self.plan(rkey(fs='old_b', **row))[1]['reflection'], 1)   # the pixel shader's reflection of another chain version

    def test_border_constant_in_rows(self):   # dm_border_off specialized as pso_build takes it (off = !border, fn4_of_b); a row that keeps the corrections stays on the device
        self.shaders()
        self.shader('pb', {'raster': {'colors': [0]}}, {'_b': [('main0', ('dm_border_off',))]})
        self.shader('pbs', {'raster': {'colors': [0]}}, {'_b': [('main0', ('dm_border_off', 'spvLinearTextureAlignmentOverride'))]})
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        bases, left = self.plan(rkey(fs='pb_b', **row), rkey(fs='pb_b', border=1, **row), rkey(fs='pbs_b', **row), rkey(fs='pb_b', size=512 - 8, **row))
        self.assertEqual(([b.frag for b in bases], left['constants']), ([('pb_b', 'main0')], 2))   # the row from before border reads as 0: the same base
        d, = po.script(self.d, [], bases)['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual((d['vertex_function_descriptor'], d['fragment_function_descriptor']), ('fnd:v_b.main0', 'fnd:pb_b.main0.host'))

    def test_pool_mark_twins_in_rows(self):   # a layout base whose pixel shader declares dm_pool_mark_off: with the marks and without (pm_pso's variant); the row's own pool_mark_off
        # does not matter (both are built), and a row that keeps the border corrections still stays on the device
        self.shaders()
        self.shader('pm', {'raster': {'colors': [0]}}, {'_b': [('main0', ('dm_border_off', 'dm_pool_mark_off'))]})
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        bases, left = self.plan(rkey(fs='pm_b', **row), rkey(fs='pm_b', border=1, **row))
        self.assertEqual(([b.frag for b in bases], left['constants']), ([('pm_b', 'main0')], 1))
        ds = po.script(self.d, [], bases)['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([(d['vertex_function_descriptor'], d['fragment_function_descriptor']) for d in ds], [('fnd:v_b.main0', 'fnd:pm_b.main0.host'), ('fnd:v_b.main0', 'fnd:pm_b.main0.host_pm')])
        self.assertEqual({k: v for k, v in ds[0].items() if k != 'fragment_function_descriptor'}, {k: v for k, v in ds[1].items() if k != 'fragment_function_descriptor'})   # the same base otherwise

    def test_a_specialized_vertex_function_after_the_first_has_a_library_of_its_own(self):   # needs_cut: a near = 0 layout base's main0_z, from <key>_b or <key>_bv
        self.shaders()
        both = [('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))]
        self.shader('vb', {'entry_z': 'main0_z', 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}, {'location': 1, 'msl_type': 'uint4'}],
                           'vin': {'shadow': [{'location': 1, 'float': 16}]}}, {'_b': both, '_bv': both})
        self.shader('pu', {'raster': {'colors': [0]}, 'entry_u': 'main0_u'}, {'_b': [('main0', ('dm_border_off',)), ('main0_u', ('dm_border_off',))]})
        plain = self.one(rkey(vs='vb_b', fs='pu_b', attrs={**self.POS, 1: (self.U4, 16, 0)}, streams={0: (20, 0)}), zero=True)
        shadow = self.one(rkey(vs='vb_b', fs='pu_b', cfmt=(73,), attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)}), zero=True)
        self.assertEqual((plain.vert, plain.frag, shadow.vert, shadow.frag), (('vb_b', 'main0_z'), ('pu_b', 'main0'), ('vb_bv', 'main0_z'), ('pu_b', 'main0_u')))
        self.assertEqual(po.cut_entries(self.d, [], [plain, shadow]), {('vb_b', 'main0_z'), ('vb_bv', 'main0_z'), ('pu_b', 'main0_u')})   # an integer target's entry_u too
        j = po.script(self.d, [], [plain, shadow])
        self.assertEqual([l['label'] for l in j['libraries']], ['vb_b@main0_z', 'pu_b', 'vb_bv@main0_z', 'pu_b@main0_u'])
        self.assertEqual([(d['vertex_function_descriptor'], d['fragment_function_descriptor']) for d in j['pipeline_descriptors']['render_pipeline_descriptors']],
                         [('fnd:vb_b.main0_z.host', 'fnd:pu_b.main0.host'), ('fnd:vb_bv.main0_z.host', 'fnd:pu_b.main0_u.host')])
        self.assertEqual(po.cut_entries(self.d, [], [self.one(rkey(vs='vb_b', fs='pu_b', attrs={**self.POS, 1: (self.U4, 16, 0)}, streams={0: (20, 0)}))]), set())   # near = -w

    def test_mixed_and_dual_source_entries_follow_the_targets(self):
        self.shaders()
        self.shader('pm', {'raster': {'colors': [0, 1]}, 'entry_u': 'main0_u', 'entry_d': 'main0_d'},
                    {'_b': [('main0', False), ('main0_u', False), ('main0_d', False)]})
        row: dict[str, Any] = dict(attrs={**self.POS, 1: (self.F2, 16, 0)}, streams={0: (24, 0)})
        self.assertEqual(self.one(rkey(fs='pm_b', cfmt=(70, 73), **row)).frag, ('pm_b', 'main0_u'))   # a float and an integer target: the typed-output entry (pso_cls)
        self.assertEqual(self.one(rkey(fs='pm_b', cfmt=(73, 70), **row)).frag, ('pm_b', 'main0_u'))   # the other way round too: its constants say which
        src1 = dict(OVER, dst_rgb=0x13)
        self.assertEqual(self.one(rkey(fs='pm_b', blend_en=1, blend={0: src1}, logic=0, **row)).frag, ('pm_b', 'main0_d'))
        self.assertEqual(self.one(rkey(fs='pm_b', blend_en=1, blend={0: OVER}, **row)).frag, ('pm_b', 'main0'))   # no second source read
        # the colour state is the specialization's: rows that differ only in it share one base
        bases, _ = self.plan(rkey(cfmt=(70,), **row), rkey(cfmt=(80,), **row), rkey(cfmt=(70,), blend_en=1, blend={0: OVER}, **row))
        self.assertEqual(len(bases), 1)

    def test_script_and_groups(self):
        self.shaders()
        b = self.one(rkey(vs='vi_b', attrs={**self.POS, 1: (self.H2, 16, 0)}, streams={0: (20, 0)}, samples=2))
        j = po.script(self.d, [], [b])
        d, = j['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual((d['vertex_function_descriptor'], d['raster_sample_count'], len(d['vertex_descriptor']['attributes']), len(d['vertex_descriptor']['layouts'])),
                         ('fnd:vi_bv.main0', 2, 18, 31))
        self.assertEqual((d['vertex_descriptor']['attributes'][16], d['vertex_descriptor']['attributes'][2], d['vertex_descriptor']['layouts'][30]),
                         ({'format': 'Half2', 'offset': 16, 'buffer_index': 16}, {}, {'stride': 32, 'step_function': 'Constant', 'step_rate': 0}))
        self.assertNotIn('alpha_to_coverage_state', d)
        self.assertEqual([n for n, _, _ in po.groups_of([('v_bp', 'main0', 'p_b', 'main0')], [('c_b', 'main0'), b, b], 5, 5, 5, 1)], ['00001', 'c00001', 'l00001', 'l00002'])


def air(kind, locs):   # the AIR metadata strings a library holds (user_locations): kind 'vertex_output' or 'fragment_input', and its [[user(locnN)]] locations
    return b'air.compile.fast_math_enable' + f'air.{kind}'.encode() + b''.join(f'user(locn{n})air.arg_type_namefloat4air.arg_namem_{n}'.encode() for n in locs)


class StandIns(unittest.TestCase):
    """The stand-ins of the R rows (plan_standins): the pulling base hybrid_get asks for when a draw of a pair the rows name misses its pipeline (pso_desc_pull: the <key>_bp function
    for the depth mode, no vertex descriptor, the fragment entry of the row's targets, its samples and alpha to coverage), the rows left without one and why, the interface check of
    GitHub issue #283 on the libraries' AIR strings, standins.tsv, and the groups"""
    d: Path
    setUp = Plan.setUp
    POS = {0: (0x2E, 0, 0)}

    def shader(self, key, j, libs, locs=None):   # Plan.shader, with the AIR strings of each library (locs: {suffix: (kind, locations)})
        Plan.shader(self, key, j, libs)  # pyright: ignore[reportArgumentType]   (Plan's helper, borrowed: it reads only self.d)
        for suf, (kind, ls) in (locs or {}).items():
            p = self.d / f'{key}{suf}.metallib'; p.write_bytes(p.read_bytes() + air(kind, ls))

    def shaders(self):
        vz = [('main0', False), ('main0_z', False)]
        vout = ('vertex_output', (1, 2))
        self.shader('v', {'entry_z': 'main0_z', 'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz, '_bp': vz}, {'_b': vout, '_bp': vout})
        self.shader('w', {'pull': {}, 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz, '_bp': vz}, {'_bp': ('vertex_output', (1,))})   # writes locn1 alone
        self.shader('nop', {'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}, {'_b': vz})   # stage inputs, no pulling library
        self.shader('np', {'vertex_inputs': []}, {'_b': vz})   # no stage input: no pulling library either, the row's own base serves
        self.shader('vl', {'pull': {}, 'layer_out': True, 'vertex_inputs': [{'location': 0}]}, {'_b': vz, '_bp': vz})
        self.shader('vb', {'pull': {}, 'vertex_inputs': [{'location': 0}]}, {'_b': vz, '_bp': [('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))]})
        self.shader('vg', {'pull': {}, 'vertex_inputs': [{'location': 0}]}, {'_b': vz})   # no _bp library on disk
        self.shader('p', {'raster': {'colors': [0, 1]}, 'entry_u': 'main0_u', 'entry_d': 'main0_d'}, {'_b': [('main0', False), ('main0_u', False), ('main0_d', False)]},
                    {'_b': ('fragment_input', (1, 2))})
        self.shader('q', {}, {'_b': [('main0', False)]}, {'_b': ('fragment_input', (2,))})   # reads locn2: not with w
        self.shader('pp', {'raster': {'primitive_id': 1}}, {'_b': [('main0', False)]})
        self.shader('pc', {}, {'_b': [('main0', True)]})
        self.shader('pn', {}, {'_b': [('main0', False)]})   # no AIR strings: nothing known, kept

    def row(self, **kw):
        args: dict[str, Any] = dict(attrs=self.POS, streams={0: (16, 0)}); args.update(kw)
        return rkey(**args)

    def plan(self, *rows, zero=False, pairs=()): return po.plan_standins(self.d, CHAIN, list(rows), zero, pairs)

    def test_the_pulling_base_hybrid_get_asks_for(self):
        self.shaders()
        s, left = self.plan(self.row(), self.row(attrs={0: (0x2E, 0, 0), 1: (0x16, 16, 0)}, streams={0: (24, 0)}))   # two layouts of one pair: one stand-in
        self.assertEqual((s, sum(left.values())), ([po.StandIn(('v_bp', 'main0'), ('p_b', 'main0'), (), (), 1, False)], 0))
        self.assertIsInstance(s[0], po.LayoutBase)   # the script and the archive key take it as a layout base with no vertex descriptor
        self.assertEqual(self.plan(self.row(), zero=True)[0][0].vert, ('v_bp', 'main0_z'))   # near = 0: pull_load's entry for the depth mode
        self.assertEqual(self.plan(self.row(cfmt=(73,)))[0][0].frag, ('p_b', 'main0_u'))   # the row's integer target: the entry pso_desc picks
        self.assertEqual(self.plan(self.row(blend_en=1, blend={0: dict(OVER, dst_rgb=0x13)}))[0][0].frag, ('p_b', 'main0_d'))
        self.assertEqual(self.plan(self.row(samples=4, a2c=1))[0][0][4:], (4, True))
        self.assertEqual(self.plan(self.row(fs='', cfmt=()))[0][0].frag, (po.NOP_LIB, po.NOP_ENTRY))   # depth only: the host's empty fragment
        self.assertEqual(self.plan(self.row(border=1, vs='vb_b'))[1]['constants'], 1)   # the row keeps the border corrections: pso_build takes the functions unspecialized
        self.assertEqual(self.plan(self.row(vs='vb_b'))[0][0].vert, ('vb_bp', 'main0'))   # dm_border_off alone: specialized as for the pair bases

    def test_a_pair_base_already_held_is_not_made_twice(self):
        self.shaders()
        base = ('v_bp', 'main0', 'p_b', 'main0')
        s, left = self.plan(self.row(), self.row(samples=4), pairs=[base])
        self.assertEqual(([x.samples for x in s], left['pair base']), ([4], 1))   # 4 samples: another base than the pair list's
        bases, _, _ = po.plan(self.d, CHAIN, [('v', 'p')], False)
        self.assertEqual(bases, [base])   # plan's base of the listed pair is the stand-in of a one-sample row

    def test_rows_left_without_one(self):
        self.shaders()
        rows = [self.row(merged=1), self.row(fz=1), self.row(atest=1), self.row(logic=1), self.row(vs='gone_b'), self.row(vs='nop_b'), self.row(vs='np_b', attrs={}, streams={}),
                self.row(vs='vl_b'), self.row(fs='pp_b'), self.row(vs='vg_b'), self.row(fs='pc_b'), self.row(vs='w_b', fs='q_b'), 'ff', self.row(vs='w_b', fs='pn_b')]
        s, left = self.plan(*rows)
        self.assertEqual(s, [po.StandIn(('w_bp', 'main0'), ('pn_b', 'main0'), (), (), 1, False)])   # pn: no AIR strings, nothing known: kept for metal-tt to judge
        self.assertEqual(left, {'key': 1, 'merged': 1, 'specialized': 1, 'side library': 2, 'reflection': 1, 'mesh': 0, 'no pulling library': 2, 'layer': 1, 'primitive ID': 1,
                                'library': 1, 'entry': 0, 'constants': 1, 'pair base': 0, 'interface': 1})
        self.assertEqual(self.plan(self.row(vs='w_b', fs='p_b'))[1]['interface'], 1)   # p reads locn1 and locn2, w writes locn1 alone (GitHub issue #283)
        self.assertEqual(len(self.plan(self.row(vs='v_b', fs='q_b'))[0]), 1)   # q's locn2 is among v's outputs

    def test_user_locations(self):
        p = self.d / 'x.metallib'
        p.write_bytes(metallib([('main0', False)]) + air('vertex_output', (0, 7, 12)) + b'user(locn7)')
        self.assertEqual(po.user_locations(p), {0, 7, 12})
        p.write_bytes(metallib([('main0', False)]) + b'air.compile.fast_math_enable')
        self.assertEqual(po.user_locations(p), set())   # AIR strings and no user location: writes or reads none
        p.write_bytes(metallib([('main0', False)]))
        self.assertIsNone(po.user_locations(p))   # no AIR strings at all: not known
        self.assertIsNone(po.user_locations(self.d / 'gone.metallib'))

    @unittest.skipUnless(shutil.which('xcrun'), 'needs the Metal compiler')
    def test_user_locations_of_real_libraries(self):   # the strings as the Metal compiler stores them: the vertex outputs and the fragment inputs, each location once
        vs = ('#include <metal_stdlib>\nusing namespace metal;\nstruct O { float4 p [[position]]; float4 a [[user(locn1)]]; half4 b [[user(locn5)]]; };\n'
              'vertex O main0(uint i [[vertex_id]]) { O o = {}; o.p = float4(i); o.a = float4(1); o.b = half4(2); return o; }\n'
              'vertex O main0_z(uint i [[vertex_id]]) { O o = {}; o.p = float4(i); return o; }\n')
        fs = ('#include <metal_stdlib>\nusing namespace metal;\nstruct I { float4 a [[user(locn5)]]; float2 c [[user(locn9)]]; };\n'
              'fragment float4 main0(I in [[stage_in]]) { return in.a + in.c.xyxy; }\n')
        with tempfile.TemporaryDirectory() as t:
            got = []
            for name, src in (('v', vs), ('f', fs)):
                m, a, lib = Path(t, f'{name}.metal'), Path(t, f'{name}.air'), Path(t, f'{name}.metallib'); m.write_text(src)
                r = subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metal', '-c', m, '-o', a], capture_output=True)
                if r.returncode: self.skipTest('no iOS Metal compiler')
                subprocess.run(['xcrun', '-sdk', 'iphoneos', 'metallib', a, '-o', lib], check=True, capture_output=True)
                got.append(po.user_locations(lib))
            self.assertEqual(got, [{1, 5}, {5, 9}])

    def test_rows_file_and_groups(self):
        self.shaders()
        s, _ = self.plan(self.row(), self.row(samples=4), self.row(fs='', cfmt=()), self.row(vs='w_b', fs='pn_b', a2c=1))
        self.assertEqual(po.standin_rows(s), 'v\tp\tmain0\t1\t0\nv\tp\tmain0\t4\t0\nv\t\tdm_nop\t1\t0\nw\tpn\tmain0\t1\t1\n')
        d = po.script(self.d, [], s)['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([(x['vertex_function_descriptor'], 'vertex_descriptor' in x, x.get('raster_sample_count', 1)) for x in d],
                         [('fnd:v_bp.main0', False, 1), ('fnd:v_bp.main0', False, 4), ('fnd:v_bp.main0', False, 1), ('fnd:w_bp.main0', False, 1)])
        lb = po.LayoutBase(('v_b', 'main0'), ('p_b', 'main0'), ((0, 'Float4', 0, 16),), ((16, 16, 'PerVertex', 1),), 1, False)
        g = po.groups_of([('v_bp', 'main0', 'p_b', 'main0')], [('c_b', 'main0'), lb, *s], 5, 5, 5, 5, 3)
        self.assertEqual([(n, len(b or c)) for n, b, c in g], [('00001', 1), ('c00001', 1), ('l00001', 1), ('s00001', 3), ('s00002', 1)])
        self.assertEqual(po.group_items(g, 's00001'), s[:3]); self.assertEqual(po.group_items(g, 's00001/b'), s[2:3]); self.assertEqual(po.group_items(g, 's00001/a/b'), s[1:2])

    def test_the_build_reads_no_rows(self):   # the R rows feed neither the shader build's padding (vs_pad) nor its inputs: pso_offline alone reads them
        tables = re.search(r'^INPUT_TABLES = (\[.*?\])', (REPO / 'dm/gfx/tools/dmsh_chain.py').read_text(), re.M)
        assert tables is not None
        self.assertIn('pso_pairs.tsv', tables.group(1)); self.assertNotIn('pso_manifest.tsv', tables.group(1)); self.assertNotIn('standins.tsv', tables.group(1))
        src = (REPO / 'dm/gfx/tools/dmsh_build.py').read_text()
        self.assertIn("for table in ('shader_pairs.tsv', 'pso_pairs.tsv'):", src); self.assertNotIn('pso_manifest', src)


class Build(unittest.TestCase):
    """main: one archive per architecture, made again only when its key changes; the stamp, rest_pairs.tsv and archive.tsv beside them"""
    def setUp(self):
        self.t = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, self.t)
        self.lib = self.t / f'b-{CHAIN}'; self.lib.mkdir()
        for k, j, funcs in (('v', {'pull': {}, 'entry_z': 'main0_z'}, [('main0', False), ('main0_z', False)]), ('f', {}, [('main0', False)]), ('c', {}, [('main0', True)])):
            (self.lib / f'{k}_b.json').write_text(json.dumps(dict({'chain': CHAIN, 'entry': 'main0'}, **j)))
            (self.lib / f'{k}_b.metallib').write_bytes(metallib(funcs))
        (self.lib / 'v_bp.metallib').write_bytes(metallib([('main0', False), ('main0_z', False)]))
        (self.lib / 'inputs.tsv').write_text('game\tX\ninputs\tY\n')
        self.prof = self.t / 'games/0100000000001000'; self.prof.mkdir(parents=True)
        (self.prof / 'game.tsv').write_text('title_id\t0100000000001000\nname\tTest\ndepth_mode\tzero\n')
        (self.prof / 'shader_pairs.tsv').write_text('# pairs\nv\tf\nv\tc\n')
        self.out, self.work, self.calls = self.t / 'out', self.t / 'work', []
        self.compiler = 'AIR-TT 1.0'

    def fake_run(self, cmd, **kw):
        cmd = [str(c) for c in cmd]
        if '-version' in cmd: return subprocess.CompletedProcess(cmd, 0, self.compiler + '\n', '')
        if '--show-sdk-version' in cmd: return subprocess.CompletedProcess(cmd, 0, '27.1\n', '')
        self.calls.append(cmd); Path(cmd[cmd.index('-o') + 1]).write_bytes(b'archive ' + cmd[cmd.index('-arch') + 1].encode())
        return subprocess.CompletedProcess(cmd, 0)

    def main(self, *extra):
        args = ['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), *(() if '--base-jobs' in extra else ('--base-jobs', '1')), *extra]   # one group of bases at a time, as these orders expect
        with mock.patch.object(po.subprocess, 'run', self.fake_run), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()):
            return po.main(args)

    def test_large_script_memory_and_compatible_archive_key(self):
        # Share the two synthetic library files but give every base a distinct entry pair.
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(512)]
        at_compile = []
        compiler = self.fake_run
        def measure(cmd, **kwargs):
            if '-o' in cmd:
                at_compile.append(tracemalloc.get_traced_memory()[0])
            return compiler(cmd, **kwargs)
        with mock.patch.object(po, 'plan', return_value=(bases, [], {})), mock.patch.object(self, 'fake_run', measure):
            tracemalloc.start()
            try:
                self.main('--os-min', '27.0')
                peak = tracemalloc.get_traced_memory()[1]
            finally:
                tracemalloc.stop()
        path = self.work / 'bases.mtl4-json'
        self.assertFalse((self.work / 'bases.mtl4-json.partial').exists())
        self.assertLess(peak, 3 * path.stat().st_size, 'serializing descriptors must not retain multiple full JSON buffers')
        self.assertEqual(len(at_compile), 1)
        self.assertLess(at_compile[0], path.stat().st_size, 'the compiler only needs the script on disk')
        config = json.loads(path.read_bytes())
        self.assertEqual(len(config['pipeline_descriptors']['render_pipeline_descriptors']), len(bases))
        # Keys from earlier builds must continue to hit. Only library locations are normalized.
        for lib in config['libraries']:
            lib['path'] = lib['label'] + '.metallib'
        inputs = dict(format=1, configuration=config, libraries=po.library_digest(self.lib, bases),
                      arch='applegpu_g19p', platform='ios', os_min='27.0', toolchain=self.compiler)
        expected = hashlib.sha256(json.dumps(inputs, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        self.assertEqual((self.work / 'key.applegpu_g19p').read_text().strip(), expected)

    def test_build_reuse_and_stamp(self):
        self.assertEqual(self.main('--gpu', 'g18p'), 0)
        self.assertEqual(len(self.calls), 1)
        c = self.calls[0]
        self.assertEqual(c[:8], ['xcrun', '-sdk', 'iphoneos', 'metal-tt', '-arch', 'applegpu_g18p', '-ios-version-min', po.ios_deployment_target()])   # the app's deployment target, not the SDK's 27.1 → 27.0
        self.assertTrue(c[8].endswith('.mtl4-json'))   # the extension metal-tt takes the Metal 4 format from
        script = json.loads(Path(c[8]).read_text())
        self.assertEqual(script['pipeline_descriptors']['render_pipeline_descriptors'][0]['vertex_function_descriptor'], 'fnd:v_bp.main0_z')   # the profile's depth_mode zero
        self.assertEqual((self.out / 'applegpu_g18p.mtl4a').read_bytes(), b'archive applegpu_g18p')
        text = (self.prof / 'shader_pairs.tsv').read_bytes()
        self.assertEqual((self.out / 'prebuilt.tsv').read_text(), po.stamp(CHAIN, True, text))
        self.assertEqual((self.out / 'rest_pairs.tsv').read_text(), 'v\tc\n')
        self.assertIn('bases\t1\n', (self.out / 'archive.tsv').read_text())
        self.assertEqual(self.main('--gpu', 'g18p'), 0); self.assertEqual(len(self.calls), 1)   # unchanged: reused
        self.assertEqual(self.main('--gpu', 'g18p,applegpu_g17p'), 0)   # another architecture: only it is built
        self.assertEqual([x[5] for x in self.calls[1:]], ['applegpu_g17p'])
        self.assertEqual(self.main('--gpu', 'g17p', '--os-min', '26.0'), 0)   # another minimum: built again; g18p no longer asked for: removed
        self.assertEqual(self.calls[-1][7], '26.0')
        self.assertEqual(sorted(p.name for p in self.out.glob('*.mtl4a')), ['applegpu_g17p.mtl4a'])
        (self.prof / 'shader_pairs.tsv').write_text('v\tf\n')   # only a device-specialized pair removed: offline bases unchanged
        self.assertEqual(self.main('--gpu', 'g17p', '--os-min', '26.0'), 0)
        self.assertEqual(len(self.calls), 3)
        self.assertFalse((self.out / 'rest_pairs.tsv').exists())

    def test_chain_move_reuses_binary_and_refreshes_metadata_for_both_platforms(self):
        for platform in ('macos', 'ios'):
            with self.subTest(platform=platform):
                self.out, self.work = self.t / f'out-{platform}', self.t / f'work-{platform}'
                args = ('--platform', platform, '--os-min', '27.0')
                self.main(*args)
                archive = self.out / 'applegpu_g19p.mtl4a'
                identity = archive.stat().st_ino, archive.stat().st_mtime_ns, archive.read_bytes()
                before = len(self.calls)
                chain = 'fedcba987654' if platform == 'macos' else 'abcdef012345'
                moved = self.t / platform / f'b-{chain}'
                shutil.copytree(self.lib, moved)
                for p in moved.glob('*_b.json'):
                    j = json.loads(p.read_text()); j['chain'] = chain; p.write_text(json.dumps(j))
                (moved / 'inputs.tsv').write_text('game\tX\ninputs\tupdated-profile\n')
                self.lib = moved
                self.assertEqual(self.main(*args), 0)
                self.assertEqual(len(self.calls), before, 'chain-only move must not invoke metal-tt')
                self.assertEqual((archive.stat().st_ino, archive.stat().st_mtime_ns, archive.read_bytes()), identity)
                self.assertEqual((self.out / 'prebuilt.tsv').read_text(), po.stamp(chain, True, (self.prof / 'shader_pairs.tsv').read_bytes()))
                self.assertIn(str(moved), (self.work / 'bases.mtl4-json').read_text())

    def test_metadata_only_changes_reuse_but_refresh_runtime_lists(self):
        self.main()
        (self.lib / 'inputs.tsv').write_text('game\tX\ninputs\tnew-profile\n')
        pairs = b'# changed comment\nv\tf\nv\tf\n'
        (self.prof / 'shader_pairs.tsv').write_bytes(pairs)
        self.main()
        self.assertEqual(len(self.calls), 1)
        self.assertFalse((self.out / 'rest_pairs.tsv').exists())
        self.assertEqual((self.out / 'prebuilt.tsv').read_text(), po.stamp(CHAIN, True, pairs))

    def test_pipeline_entry_and_descriptor_changes_rebuild(self):
        self.main()
        self.main('--depth', 'gl')
        self.assertEqual(len(self.calls), 2)
        original = po.script
        def changed(lib_dir, bases, computes=()):
            config = original(lib_dir, bases, computes)
            config['pipeline_descriptors']['render_pipeline_descriptors'][0]['raster_sample_count'] = 4
            return config
        with mock.patch.object(po, 'script', changed):
            self.main('--depth', 'gl')
            self.assertEqual(len(self.calls), 3)
            self.main('--depth', 'gl')
            self.assertEqual(len(self.calls), 3)

    def test_platform_minimum_and_compiler_changes_rebuild(self):
        self.main('--platform', 'ios', '--os-min', '27.0')
        self.main('--platform', 'macos', '--os-min', '27.0')
        self.assertEqual(len(self.calls), 2)
        self.main('--platform', 'macos', '--os-min', '26.0')
        self.assertEqual(len(self.calls), 3)
        self.compiler = 'AIR-TT 2.0'
        self.main('--platform', 'macos', '--os-min', '26.0')
        self.assertEqual(len(self.calls), 4)

    def test_missing_archive_and_legacy_key_rebuild(self):
        self.main()
        (self.out / 'applegpu_g19p.mtl4a').unlink()
        self.main()
        self.assertEqual(len(self.calls), 2)
        (self.work / 'key.applegpu_g19p').write_text('legacy-cache-key\n')
        self.main()
        self.assertEqual(len(self.calls), 3)

    def test_stale_reflection_cannot_reuse_archive(self):
        self.main()
        p = self.lib / 'v_b.json'
        j = json.loads(p.read_text()); j['chain'] = 'stale'; p.write_text(json.dumps(j))
        with self.assertRaises(SystemExit): self.main()
        self.assertEqual(len(self.calls), 1)

    def test_ios_takes_the_apps_deployment_target(self):   # the app's minimum from dm/ios/project.yml; the SDK's major version only without the project
        project = (Path(str(po.__file__)).resolve().parents[2] / 'ios/project.yml').read_text()
        self.assertIn(f'iOS: "{po.ios_deployment_target()}"', project)
        self.assertEqual(po.ios_deployment_target(self.t / 'none.yml'), None)
        (self.t / 'p.yml').write_text('options:\n  deploymentTarget:\n    iOS: "28.1"   # note\n')
        self.assertEqual(po.ios_deployment_target(self.t / 'p.yml'), '28.1')
        with mock.patch.object(po.ios_deployment_target, '__defaults__', (self.t / 'p.yml',)):
            self.assertEqual(po.os_min_default('ios'), '28.1')
        with mock.patch.object(po.ios_deployment_target, '__defaults__', (self.t / 'none.yml',)), mock.patch.object(po.subprocess, 'run', self.fake_run):
            self.assertEqual(po.os_min_default('ios'), '27.0')   # the fake SDK's 27.1

    def test_macos_takes_this_macs_major_version(self):   # not the SDK's: Xcode 27.1's SDK is 27.0 on macOS 26.6, which cannot open a 27.0 archive (GitHub issue #673)
        def run(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if cmd == ['sw_vers', '-productVersion']: return subprocess.CompletedProcess(cmd, 0, '26.6.2\n', '')
            return self.fake_run(cmd)
        with mock.patch.object(po.subprocess, 'run', run), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--platform', 'macos', '--gpu', 'g16s']), 0)
        self.assertEqual(self.calls[0][:8], ['xcrun', '-sdk', 'macosx', 'metal-tt', '-arch', 'applegpu_g16s', '-macos-version-min', '26.0'])

    def test_depth_override_and_bad_key(self):
        self.main('--depth', 'gl', '--script-only')
        self.assertIn('depth\tnear=-w\n', (self.out / 'prebuilt.tsv').read_text()); self.assertEqual(self.calls, [])
        (self.prof / 'game.tsv').write_text('title_id\t0100000000001000\nname\tTest\ndepth_mode\tnear0\n')
        with self.assertRaises(SystemExit): self.main('--script-only')

    def test_profile_archives_match_observed_depth(self):
        # Issue #758 and its seven-game follow-up, then four found by reading the NSP script's check boots: these builds' NVN calls select near=0 (evidence in each game note).
        # Exercise the real profiles through the builder with synthetic pairs: an omitted key must not quietly build main0.
        profiles = ('01008CF01BAAC000', '010089C01E9CA000', '010056B015FE8000', '01007BB017812000',
                    '01003E601E324000', '010020400E1C2000', '0100429011144000', '010014C011146000',
                    '0100ACD0163D0000', '010040801A4C8000', '0100C49025D3E000', '0100A3900C3E2000',
                    '01006A800016E000',   # Super Smash Bros. Ultimate: a player's start log (its note)
                    '0400E88025B1A000',   # Star Fox: a Mac app's start log (its note)
                    '0100606026F12000')   # FINAL FANTASY RESONANCE: the owner's iPhone start log (its note; NXNative d144e6e8b)
        for gid in profiles:
            with self.subTest(game=gid):
                self.main('--game', gid, '--pairs', str(self.prof / 'shader_pairs.tsv'), '--script-only')
                self.assertIn('depth\tnear=0\n', (self.out / 'prebuilt.tsv').read_text())
                script = json.loads(next(self.work.glob('*.mtl4-json')).read_text())
                self.assertEqual(script['pipeline_descriptors']['render_pipeline_descriptors'][0]['vertex_function_descriptor'], 'fnd:v_bp.main0_z')

    def test_library_content_invalidates_archive(self):
        self.main()
        for name in ('v_bp', 'f_b'):
            with self.subTest(library=name):
                lib = self.lib / f'{name}.metallib'
                lib.write_bytes(lib.read_bytes() + b'changed GPU program')   # same entries, reflection and profile inputs
                before = len(self.calls)
                self.main()
                self.assertEqual(len(self.calls), before + 1)
                self.main()
                self.assertEqual(len(self.calls), before + 1)   # unchanged bytes still reuse the archive

    def test_constant_only_pairs_are_left_to_device(self):
        self.main()   # remove the previous archive when no pair can be built offline anymore
        (self.prof / 'shader_pairs.tsv').write_text('v\tc\n')
        before = len(self.calls)
        self.assertEqual(self.main(), 0)
        self.assertEqual(len(self.calls), before)
        self.assertEqual(list(self.out.glob('*.mtl4a')), [])
        self.assertEqual((self.out / 'rest_pairs.tsv').read_text(), 'v\tc\n')
        self.assertEqual((self.out / 'prebuilt.tsv').read_text(), po.stamp(CHAIN, True, b'v\tc\n'))
        self.assertIn('bases\t0\n', (self.out / 'archive.tsv').read_text())

    def test_no_pairs_builds_nothing(self):   # GitHub issue #338: a header-only shader_pairs.tsv is nothing to build, not an error
        self.main()
        (self.prof / 'shader_pairs.tsv').write_text('# pairs\n')
        before = len(self.calls)
        self.assertEqual(self.main(), 0)
        self.assertEqual(len(self.calls), before)
        self.assertEqual(list(self.out.glob('*.mtl4a')), [])   # the old archive goes: mac_pso() then packs the app without one
        self.assertFalse((self.out / 'rest_pairs.tsv').exists())
        self.assertIn('bases\t0\n', (self.out / 'archive.tsv').read_text())

    def test_cover_only_pairs_skip_bases_and_keep_compute(self):
        (self.prof / 'shader_pairs.tsv').write_text('# kind: evidence\n# cover: single-stage padding pairs\nv\tf\n')
        (self.prof / 'shader_map.tsv').write_text('# map\npkg\t0\tcompute\tc\tsrc\n')
        (self.lib / 'c_b.metallib').write_bytes(metallib([('main0', False)]))
        self.assertEqual(self.main('--gpu', 'g18p'), 0)
        self.assertEqual(len(self.calls), 1)
        script = json.loads(next(self.work.glob('*.mtl4-json')).read_text())
        self.assertEqual(script['pipeline_descriptors'].get('render_pipeline_descriptors', []), [])
        self.assertEqual(len(script['pipeline_descriptors']['compute_pipeline_descriptors']), 1)
        self.assertIn('bases\t0\nrest\t0\ncompute\t1\n', (self.out / 'archive.tsv').read_text())

    def test_pairs_all_left_out_is_an_error(self):   # pairs whose libraries the host would not take: still a failure
        (self.prof / 'shader_pairs.tsv').write_text('x\ty\n')
        with self.assertRaises(SystemExit): self.main()

    def test_metal_tt_failure_leaves_no_archive(self):
        def fail(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if '-version' in cmd or '--show-sdk-version' in cmd: return self.fake_run(cmd)
            return subprocess.CompletedProcess(cmd, 1)
        with mock.patch.object(po.subprocess, 'run', fail), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit):
            po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work)])
        self.assertEqual(list(self.out.glob('*.mtl4a')), [])

    def batched_runner(self, fail_compile=None, fail_merge=False):
        original = self.fake_run
        observed = []
        def run(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if 'metal-pack' in cmd:
                pieces = [Path(p) for p in cmd if p.endswith('.mtl4a')]
                observed.append(('merge', len(pieces)))
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b''.join(p.read_bytes() for p in pieces))
                return subprocess.CompletedProcess(cmd, 1 if fail_merge else 0)
            if 'metal-tt' in cmd and '-o' in cmd:
                js = next(Path(p) for p in cmd if p.endswith('.mtl4-json'))
                config = json.loads(js.read_text())
                names = [f['name'] for f in config['function_descriptors']['library_function_descriptors'] if f['library'] == 'lib:v_bp']
                observed.append(('compile', names))
                if fail_compile in names:
                    Path(cmd[cmd.index('-o') + 1]).write_bytes(b'partial')
                    return subprocess.CompletedProcess(cmd, 1)
            return original(cmd, **kw)
        return run, observed

    def test_batched_archive_reuses_pilot_and_normal_archive_key(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(5)]
        runner, observed = self.batched_runner()
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})):
            # An isolated pilot is the exact cache entry the complete build will consume.
            with mock.patch.object(po.subprocess, 'run', runner), contextlib.redirect_stdout(io.StringIO()):
                po.compile_batch(self.lib, bases[:2], self.work/'batches.applegpu_g19p/00001', 'applegpu_g19p', 'ios', '27.0', self.compiler)
            self.main('--batch-size', '2', '--os-min', '27.0')
            self.assertEqual(observed, [('compile',['vertex0','vertex1']),('compile',['vertex2','vertex3']),('compile',['vertex4']),('merge',3)])
            before = list(observed)
            self.main('--os-min', '27.0')
            self.assertEqual(observed, before, 'the normal packer must reuse the complete merged archive')
            self.assertIn('bases\t5\n', (self.out/'archive.tsv').read_text())

    def test_batch_failure_preserves_completed_work_and_publishes_nothing(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(5)]
        runner, observed = self.batched_runner(fail_compile='vertex2')
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})), self.assertRaises(SystemExit):
            self.main('--batch-size','2','--os-min','27.0')
        self.assertEqual(observed, [('compile',['vertex0','vertex1']),('compile',['vertex2','vertex3'])])
        self.assertFalse((self.out/'prebuilt.tsv').exists())
        self.assertFalse((self.work/'key.applegpu_g19p').exists())
        self.assertFalse(list(self.out.glob('*.mtl4a')))
        self.assertFalse(list(self.work.rglob('*.partial')))
        first = self.work/'batches.applegpu_g19p/00001/applegpu_g19p.mtl4a'
        self.assertTrue(first.is_file()); identity = first.stat().st_mtime_ns
        runner, observed = self.batched_runner()
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})):
            self.main('--batch-size','2','--os-min','27.0')
        self.assertEqual(first.stat().st_mtime_ns, identity)
        self.assertEqual(observed, [('compile',['vertex2','vertex3']),('compile',['vertex4']),('merge',3)])

    def test_parallel_batch_failure_publishes_nothing(self):   # groups of bases at once (base_jobs): the failed one still stops the build, after the groups under way
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(7)]
        runner, observed = self.batched_runner(fail_compile='vertex2')
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})), self.assertRaises(SystemExit):
            self.main('--batch-size','2','--os-min','27.0','--base-jobs','3')
        self.assertIn(('compile',['vertex2','vertex3']), observed); self.assertFalse([o for o in observed if o[0] == 'merge'])
        self.assertFalse((self.out/'prebuilt.tsv').exists())
        self.assertFalse((self.work/'key.applegpu_g19p').exists())
        self.assertFalse(list(self.out.glob('*.mtl4a')))

    def test_merge_failure_never_publishes_partial_archive(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(3)]
        runner, _ = self.batched_runner(fail_merge=True)
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})), self.assertRaises(SystemExit):
            self.main('--batch-size','2','--os-min','27.0')
        self.assertFalse(list(self.out.glob('*.mtl4a')))
        self.assertFalse((self.out/'prebuilt.tsv').exists())
        self.assertFalse((self.work/'key.applegpu_g19p').exists())
        self.assertFalse(list(self.work.rglob('*.partial')))
        runner, observed = self.batched_runner()
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})):
            self.main('--batch-size','2','--os-min','27.0')
        self.assertEqual(observed, [('merge',2)])

    def test_groups_are_the_default_above_the_batch_size(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(3)]
        for size, want in ((2, [('merge', 2)]), (3, [])):   # more bases than a group: groups, merged; as many: one compiler run, no merge
            shutil.rmtree(self.work, ignore_errors=True); shutil.rmtree(self.out, ignore_errors=True)
            runner, observed = self.batched_runner()
            with mock.patch.object(po, 'BATCH', size), mock.patch.object(po, 'plan', return_value=(bases, [], {})), mock.patch.object(self, 'fake_run', runner):
                self.main('--os-min', '27.0')
            self.assertEqual([x for x in observed if x[0] == 'merge'], want)
            self.assertTrue((self.out / 'applegpu_g19p.mtl4a').is_file())
        shutil.rmtree(self.work); shutil.rmtree(self.out)
        runner, observed = self.batched_runner()
        with mock.patch.object(po, 'BATCH', 2), mock.patch.object(po, 'plan', return_value=(bases, [], {})), mock.patch.object(self, 'fake_run', runner):
            self.main('--os-min', '27.0', '--batch-size', '0')   # 0: one compiler run
        self.assertEqual(observed, [('compile', ['vertex0', 'vertex1', 'vertex2'])])

    def test_groups_of_a_longer_list_are_removed(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(4)]
        runner, _ = self.batched_runner()
        with mock.patch.object(po, 'plan', return_value=(bases, [], {})), mock.patch.object(self, 'fake_run', runner):
            self.main('--batch-size', '1', '--os-min', '27.0')
        groups = self.work / 'batches.applegpu_g19p'
        self.assertEqual(sorted(d.name for d in groups.iterdir()), ['00001', '00002', '00003', '00004'])
        with mock.patch.object(po, 'plan', return_value=(bases[:2], [], {})), mock.patch.object(self, 'fake_run', runner):
            self.main('--batch-size', '1', '--os-min', '27.0')
        self.assertEqual(sorted(d.name for d in groups.iterdir()), ['00001', '00002'])

    def test_compute_pipelines_are_groups_of_their_own(self):
        (self.prof / 'shader_map.tsv').write_text('package\tindex\tstage\tdm_ctl_sha16\tsource\ncs\t0\tcompute\tk\tx\ncs\t1\tcompute\tkc\tx\n')
        (self.prof / 'pso_manifest.tsv').write_text('# list\nC\tk_b\n')
        for k, const in (('k', False), ('kc', True)):
            (self.lib / f'{k}_b.json').write_text(json.dumps({'chain': CHAIN, 'stage': 'cs', 'entry': 'main0'}))
            (self.lib / f'{k}_b.metallib').write_bytes(metallib([('main0', const)]))
        runner, observed = self.batched_runner()
        def computes(): return [f['library'] for f in json.loads((self.work / 'bases.mtl4-json').read_text())['function_descriptors']['library_function_descriptors'] if f['library'].startswith('lib:k')]
        with mock.patch.object(self, 'fake_run', runner):
            self.main('--os-min', '27.0')
            self.assertEqual(observed, [('compile', ['main0_z']), ('compile', []), ('merge', 2)])   # the bases, the compute pipelines, one archive
            self.assertEqual(computes(), ['lib:k_b'])   # kc has function constants: left to the host
            self.assertIn('compute\t1\n', (self.out / 'archive.tsv').read_text())
            self.assertEqual(sorted(d.name for d in (self.work / 'batches.applegpu_g19p').iterdir()), ['00001', 'c00001'])
            observed.clear(); self.main('--os-min', '27.0'); self.assertEqual(observed, [])   # unchanged: the archive reused
            (self.prof / 'shader_pairs.tsv').write_text('v\tc\nv\tf\n')   # other pair lists, the same bases and compute pipelines: the archive reused
            observed.clear(); self.main('--os-min', '27.0'); self.assertEqual(observed, [])
            observed.clear(); self.main('--os-min', '27.0', '--depth', 'gl'); self.assertEqual(observed, [('compile', ['main0']), ('merge', 2)])   # other bases: the compute group kept
            (self.lib / 'k_b.metallib').write_bytes(metallib([('main0', False), ('other', False)]))   # another compute library: its group again, the bases kept
            observed.clear(); self.main('--os-min', '27.0', '--depth', 'gl'); self.assertEqual(observed, [('compile', []), ('merge', 2)])
            observed.clear(); self.main('--os-min', '27.0', '--depth', 'gl', '--no-compute'); self.assertEqual(observed, [('compile', ['main0'])])   # bases alone: one compiler run
            self.assertIn('compute\t0\n', (self.out / 'archive.tsv').read_text())

    def test_compute_pipelines_alone_make_an_archive(self):   # no base (every pair has function constants), but compute shaders: still an archive
        (self.prof / 'shader_pairs.tsv').write_text('v\tc\n')
        (self.prof / 'shader_map.tsv').write_text('p\ti\tstage\tkey\ts\ncs\t0\tcompute\tk\tx\n')
        (self.lib / 'k_b.json').write_text(json.dumps({'chain': CHAIN, 'stage': 'cs', 'entry': 'main0'})); (self.lib / 'k_b.metallib').write_bytes(metallib([('main0', False)]))
        self.assertEqual(self.main('--gpu', 'g18p'), 0)
        self.assertEqual(len(self.calls), 1)
        self.assertTrue((self.out / 'applegpu_g18p.mtl4a').is_file())
        self.assertEqual((self.out / 'rest_pairs.tsv').read_text(), 'v\tc\n')

    def test_only_changed_batch_is_recompiled(self):
        bases = [('v_bp', f'vertex{i}', 'f_b', 'main0') for i in range(5)]
        runner, observed = self.batched_runner()
        with mock.patch.object(self, 'fake_run', runner), mock.patch.object(po, 'plan', return_value=(bases, [], {})):
            self.main('--batch-size','2','--os-min','27.0')
            observed.clear(); bases[0] = ('v_bp','changed','f_b','main0')
            self.main('--batch-size','2','--os-min','27.0')
        self.assertEqual(observed, [('compile',['changed','vertex1']),('merge',3)])

    def test_low_disk_space_stops_before_metal_tt(self):   # Cruis'n Blast: a full volume made metal-tt fail with only "applegpu-nt command failed"
        self.work.mkdir(parents=True); (self.work / 'translate-0001').write_bytes(b'x'); (self.work / 'a.airp').write_bytes(b'x')
        with mock.patch.object(po.shutil, 'disk_usage', return_value=shutil._ntuple_diskusage(1 << 40, 1 << 40, 300 << 20)), mock.patch.object(po.vol_space, '_statfs', lambda p: None), mock.patch.object(po.vol_space, 'important_bytes', lambda p: None), \
                self.assertRaises(SystemExit) as e: self.main()
        self.assertIn('GB free', str(e.exception)); self.assertEqual(self.calls, [])
        self.assertEqual(sorted(p.name for p in self.work.iterdir()), ['bases.mtl4-json'])   # a failed run's temporaries cleared

    def failed_run(self, free_with_temporaries):   # metal-tt passes the check with plenty free, then fails having written its temporaries, which take the free space down until they are cleared; the error text and what is left in the work folder
        def fail(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if '-version' in cmd or '--show-sdk-version' in cmd: return self.fake_run(cmd)
            (self.work / 'translate-0001').mkdir(); (self.work / 'translate-0001/x').write_bytes(b'x'); (self.work / 'a.airp').write_bytes(b'x')
            return subprocess.CompletedProcess(cmd, 1)
        usage = lambda _: shutil._ntuple_diskusage(1 << 40, 1 << 40, free_with_temporaries if (self.work / 'a.airp').exists() else 100 << 30)
        with mock.patch.object(po.subprocess, 'run', fail), mock.patch.object(po.shutil, 'disk_usage', usage), \
                mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()), self.assertRaises(SystemExit) as e:
            po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work)])
        return str(e.exception), {p.name for p in self.work.iterdir()}

    def test_metal_tt_failure_on_a_full_volume_says_so(self):   # the free space as it failed, not after its temporaries are cleared: clearing them brings it back above the estimate
        text, left = self.failed_run(100 << 20)
        self.assertIn('0.1 GB free', text); self.assertIn('likely out of disk space', text)
        self.assertFalse({'translate-0001', 'a.airp'} & left)

    def test_metal_tt_failure_with_room_does_not_blame_the_disk(self):
        text, left = self.failed_run(10 << 30)
        self.assertNotIn('out of disk space', text); self.assertIn('metal-tt failed', text)
        self.assertFalse({'translate-0001', 'a.airp'} & left)


    def mesh_profile(self):
        for k, j, funcs in (('t', {'mesh_stage': {'kind': 'ts', 'threads': 1, 'payload': 4, 'task': True}}, [('main0', False)]),
                            ('m', {'mesh_stage': {'kind': 'ms', 'threads': 1, 'task': True}}, [('main0', False)])):
            (self.lib / f'{k}_b.json').write_text(json.dumps(dict({'chain': CHAIN, 'entry': 'main0'}, **j))); (self.lib / f'{k}_b.metallib').write_bytes(metallib(funcs))
        (self.prof / 'pso_manifest.tsv').write_text(f'# list\nM\tt_b\t{skey(fs="f_b")}\nM\tt_b\t{skey(fs="c_b")}\n')   # c has function constants: left to the device

    def test_task_mesh_pipelines_are_groups_of_their_own(self):
        self.mesh_profile()
        observed = []
        def runner(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if 'metal-tt' in cmd and '-o' in cmd:
                kinds = json.loads(next(Path(p) for p in cmd if p.endswith('.mtl4-json')).read_text())['pipeline_descriptors']
                observed.append(sorted(k for k, v in kinds.items() if v))
            if 'metal-pack' in cmd:
                observed.append(('merge', sum(p.endswith('.mtl4a') for p in cmd)))
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b'merged'); return subprocess.CompletedProcess(cmd, 0)
            return self.fake_run(cmd, **kw)
        with mock.patch.object(po.subprocess, 'run', runner), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()) as out:
            po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0'])
        self.assertIn('2 task / mesh rows: 1 task / mesh pipelines, left out: key 0, reflection 0, stages 0, library 0, entry 0, constants 1', out.getvalue())
        self.assertEqual(observed, [['render_pipeline_descriptors'], ['mesh_render_pipeline_descriptors'], ('merge', 2)])   # the bases, the task / mesh pipelines, one archive
        self.assertEqual(sorted(d.name for d in (self.work / 'batches.applegpu_g19p').iterdir()), ['00001', 'm00001'])
        self.assertIn('mesh\t1\n', (self.out / 'archive.tsv').read_text())
        self.assertTrue((self.work / 'key.applegpu_g19p').is_file())
        observed.clear(); self.main('--os-min', '27.0'); self.assertEqual(observed, [])   # unchanged: reused
        self.main('--os-min', '27.0', '--no-mesh'); self.assertIn('mesh\t0\n', (self.out / 'archive.tsv').read_text())

    def test_a_refused_task_mesh_group_leaves_the_rest_of_the_archive(self):   # GitHub issue #283: one refused pipeline must not cost the bases
        self.mesh_profile()
        refuse = [True]
        def runner(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if 'metal-tt' in cmd and '-o' in cmd and refuse[0] and 'mesh_render_pipeline_descriptors' in next(Path(p) for p in cmd if p.endswith('.mtl4-json')).read_text():
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b'partial'); return subprocess.CompletedProcess(cmd, 1)
            if 'metal-pack' in cmd:
                self.calls.append(cmd); Path(cmd[cmd.index('-o') + 1]).write_bytes(b'merged'); return subprocess.CompletedProcess(cmd, 0)
            return self.fake_run(cmd, **kw)
        with mock.patch.object(po.subprocess, 'run', runner), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0']), 0)
            self.assertIn('[RED] pso_offline: applegpu_g19p: batch 2/2 (1 task / mesh pipelines) left out of the archive', out.getvalue())
            self.assertTrue((self.out / 'applegpu_g19p.mtl4a').is_file())   # the bases shipped
            self.assertEqual(sum('00001' in c for c in self.calls[-1]), 1)
            # the refusal is kept by the group's own inputs and the archive's key written: the next build with the same inputs reuses the archive, with neither metal-tt nor a merge
            self.assertTrue((self.work / 'key.applegpu_g19p').is_file()); self.assertTrue((self.work / 'batches.applegpu_g19p/m00001/refused.applegpu_g19p').is_file())
            n, tt = len(self.calls), [0]
            def counting(cmd, **kw):
                tt[0] += 'metal-tt' in [str(c) for c in cmd] and '-o' in [str(c) for c in cmd]; return runner(cmd, **kw)
            with mock.patch.object(po.subprocess, 'run', counting):
                out.truncate(0); out.seek(0)
                po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0'])
                self.assertEqual((len(self.calls), tt[0]), (n, 0))
                self.assertIn('applegpu_g19p: reused', out.getvalue()); self.assertIn('[RED] pso_offline: applegpu_g19p: group(s) m00001 left out of the archive', out.getvalue())
                # removing the refusal by hand, as the red line says, tries that group again with the same inputs (refused again here) instead of reusing the archive without it
                (self.work / 'batches.applegpu_g19p/m00001/refused.applegpu_g19p').unlink()
                out.truncate(0); out.seek(0)
                po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0'])
                self.assertEqual(tt[0], 1); self.assertNotIn('applegpu_g19p: reused', out.getvalue())
                self.assertIn('refused.applegpu_g19p of group(s) m00001 removed: trying again', out.getvalue())
                self.assertTrue((self.work / 'batches.applegpu_g19p/m00001/refused.applegpu_g19p').is_file())
                self.assertEqual((self.work / 'key.applegpu_g19p').read_text().splitlines()[1:], ['refused\tm00001'])
                # the group's inputs change (its library): compiled again, now accepted, and merged with the bases
                refuse[0] = False
                (self.lib / 't_b.metallib').write_bytes((self.lib / 't_b.metallib').read_bytes() + b'changed GPU program')
                po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0'])
            self.assertTrue((self.work / 'key.applegpu_g19p').is_file()); self.assertFalse((self.work / 'batches.applegpu_g19p/m00001/refused.applegpu_g19p').exists())
            self.assertEqual(sum(p.endswith('.mtl4a') for p in self.calls[-1]), 2)
            self.assertGreater(len(self.calls), n)

    def test_a_task_mesh_group_that_fails_otherwise_is_tried_again(self):   # a compiler killed (no exit of its own) is no refusal: no key, and the next build compiles the group again
        self.mesh_profile()
        kill = [True]
        def runner(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if 'metal-tt' in cmd and '-o' in cmd and kill[0] and 'mesh_render_pipeline_descriptors' in next(Path(p) for p in cmd if p.endswith('.mtl4-json')).read_text():
                return subprocess.CompletedProcess(cmd, -9)
            if 'metal-pack' in cmd:
                self.calls.append(cmd); Path(cmd[cmd.index('-o') + 1]).write_bytes(b'merged'); return subprocess.CompletedProcess(cmd, 0)
            return self.fake_run(cmd, **kw)
        args = ['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0']
        with mock.patch.object(po.subprocess, 'run', runner), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()):
            po.main(args)
            self.assertFalse((self.work / 'key.applegpu_g19p').exists()); self.assertFalse((self.work / 'batches.applegpu_g19p/m00001/refused.applegpu_g19p').exists())
            kill[0] = False; po.main(args)
        self.assertTrue((self.work / 'key.applegpu_g19p').is_file()); self.assertEqual(sum(p.endswith('.mtl4a') for p in self.calls[-1]), 2)


    def layout_profile(self, n=3, bad=None):   # R rows: n layout bases (strides 16, 20, ...; row `bad` with 4 samples), and one whose pixel shader has function constants
        (self.lib / 'lv_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0', 'entry_z': 'main0_z', 'vertex_inputs': [{'location': 0, 'msl_type': 'float4'}]}))
        (self.lib / 'lv_b.metallib').write_bytes(metallib([('main0', False), ('main0_z', False)]))
        rows = [rkey(vs='lv_b', fs='f_b', attrs={0: (0x2E, 0, 0)}, streams={0: (16 + 4 * i, 0)}, samples=4 if i == bad else 1) for i in range(n)]
        (self.prof / 'pso_manifest.tsv').write_text('# list\n' + ''.join(f'R\t{r}\n' for r in [*rows, rkey(vs='lv_b', fs='c_b', attrs={0: (0x2E, 0, 0)}, streams={0: (16, 0)})]))

    def layout_runner(self, refuse=lambda text: False, observed=None):
        def runner(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if 'metal-tt' in cmd and '-o' in cmd:
                text = next(Path(p) for p in cmd if p.endswith('.mtl4-json')).read_text()
                if observed is not None: observed.append(text)
                if refuse(text): return subprocess.CompletedProcess(cmd, 1)
            if 'metal-pack' in cmd:
                self.calls.append(cmd); Path(cmd[cmd.index('-o') + 1]).write_bytes(b'merged'); return subprocess.CompletedProcess(cmd, 0)
            return self.fake_run(cmd, **kw)
        return runner

    def run_main(self, runner, *extra):
        with mock.patch.object(po.subprocess, 'run', runner), mock.patch.dict(os.environ, DM_GAMES_DIR=str(self.prof.parent)), contextlib.redirect_stdout(io.StringIO()) as out:
            r = po.main(['--game', '0100000000001000', '--msl', str(self.lib), '--out', str(self.out), '--work', str(self.work), '--os-min', '27.0', *extra])
        return r, out.getvalue()

    def test_layout_bases_are_groups_of_their_own(self):
        self.layout_profile()
        seen = []
        r, out = self.run_main(self.layout_runner(observed=seen))
        self.assertEqual(r, 0)
        self.assertIn('4 render rows: 3 layout bases, left out: key 0, merged 0, specialized 0, side library 0, reflection 0, mesh 0, layer 0, primitive ID 0, library 0, entry 0, '
                      'constants 1, format 0, stride 0', out)
        self.assertIn('metal-tt, 1 bases, 0 compute pipelines, 0 task / mesh pipelines, 3 layout bases', out)
        self.assertEqual(sorted(d.name for d in (self.work / 'batches.applegpu_g19p').iterdir()), ['00001', 'l00001'])   # the layout bases always in a group of their own
        layout = json.loads(seen[-1])['pipeline_descriptors']['render_pipeline_descriptors']
        self.assertEqual([d['vertex_descriptor']['layouts'][16]['stride'] for d in layout], [16, 20, 24])
        self.assertEqual({d['vertex_function_descriptor'] for d in layout}, {'fnd:lv_b.main0_z'})   # the profile's depth_mode zero
        tsv = (self.out / 'archive.tsv').read_text()
        self.assertIn('layout\t3\n', tsv); self.assertIn('layout_rows\t4\tconstants 1\n', tsv); self.assertNotIn('left_out', tsv)
        seen.clear(); self.run_main(self.layout_runner(observed=seen)); self.assertEqual(seen, [])   # unchanged: reused
        self.run_main(self.layout_runner(), '--no-layout')
        self.assertIn('layout\t0\nlayout_rows\t0\n', (self.out / 'archive.tsv').read_text())

    def test_layout_bases_alone_make_an_archive(self):   # Persona 4 Golden: no pair the archive can hold, but R rows: an archive of layout bases, not "no base to build"
        self.layout_profile()
        (self.prof / 'shader_pairs.tsv').write_text('x\ty\n')   # a pair the host leaves out (no reflection)
        r, out = self.run_main(self.layout_runner())
        self.assertEqual(r, 0); self.assertNotIn('no base to build', out)
        self.assertTrue((self.out / 'applegpu_g19p.mtl4a').is_file())
        tsv = (self.out / 'archive.tsv').read_text(); self.assertIn('bases\t0\n', tsv); self.assertIn('layout\t3\n', tsv); self.assertIn('arch\tapplegpu_g19p\n', tsv)
        (self.prof / 'shader_pairs.tsv').write_text('# pairs\n')   # a header alone (GitHub issue #338): still the layout bases
        r, out = self.run_main(self.layout_runner())
        self.assertEqual(r, 0); self.assertNotIn('nothing to build', out); self.assertTrue((self.out / 'applegpu_g19p.mtl4a').is_file())
        r, out = self.run_main(self.layout_runner(), '--no-layout', '--no-compute')   # nothing at all: no archive, as before
        self.assertEqual(list(self.out.glob('*.mtl4a')), []); self.assertIn('nothing to build, no archive', out)

    def test_a_refused_layout_group_is_compiled_in_halves(self):   # one base metal-tt refuses costs only itself, not its group of up to 64
        self.layout_profile(n=4, bad=2)
        bad = lambda text: '"raster_sample_count": 4' in text
        seen = []
        r, out = self.run_main(self.layout_runner(bad, seen))
        self.assertEqual(r, 0)
        self.assertIn('(4 layout bases) refused by metal-tt: compiling it in halves', out)
        self.assertIn('(1 layout bases, l00001/b/a) left out of the archive', out)
        g = self.work / 'batches.applegpu_g19p'
        self.assertEqual([p.relative_to(g).as_posix() for p in sorted(g.rglob('refused.applegpu_g19p'))], ['l00001/b/a/refused.applegpu_g19p', 'l00001/b/refused.applegpu_g19p',
                                                                                                           'l00001/refused.applegpu_g19p'])
        self.assertEqual(sum(p.endswith('.mtl4a') for p in self.calls[-1]), 3)   # the bases, l00001/a and l00001/b/b
        self.assertEqual(len(seen), 6)   # the bases, the group, a, b, b/a, b/b
        self.assertEqual((self.work / 'key.applegpu_g19p').read_text().splitlines()[1:], ['refused\tl00001/b/a'])
        self.assertIn('left_out\tapplegpu_g19p\tl00001/b/a\n', (self.out / 'archive.tsv').read_text())
        seen.clear(); r, out = self.run_main(self.layout_runner(bad, seen))   # the same inputs: reused, with neither metal-tt nor a merge
        self.assertEqual(seen, []); self.assertIn('group(s) l00001/b/a left out of the archive', out)
        self.assertIn('left_out\tapplegpu_g19p\tl00001/b/a\n', (self.out / 'archive.tsv').read_text())
        (g / 'l00001/b/a/refused.applegpu_g19p').unlink()   # tried again by hand: only that base is compiled again (the group's and b's refusals still hold)
        seen.clear(); r, out = self.run_main(self.layout_runner(bad, seen))
        self.assertEqual(len(seen), 1); self.assertIn('refused.applegpu_g19p of group(s) l00001/b/a removed: trying again', out)
        self.layout_profile(n=4)   # the bad row gone: the group compiles whole, its old halves are removed
        seen.clear(); r, out = self.run_main(self.layout_runner(bad, seen))
        self.assertEqual(len(seen), 1); self.assertFalse((g / 'l00001/a').exists()); self.assertFalse((g / 'l00001/b').exists())
        self.assertEqual((self.work / 'key.applegpu_g19p').read_text().splitlines()[1:], [])
        self.assertNotIn('left_out', (self.out / 'archive.tsv').read_text())

    def test_a_layout_group_that_fails_otherwise_is_not_halved(self):   # a compiler killed is no refusal: the group is left out whole, no key, and the next build tries it again
        self.layout_profile(n=4)
        kill = [True]
        def runner(cmd, **kw):
            cmd = [str(c) for c in cmd]
            if kill[0] and 'metal-tt' in cmd and '-o' in cmd and 'vertex_descriptor' in next(Path(p) for p in cmd if p.endswith('.mtl4-json')).read_text():
                return subprocess.CompletedProcess(cmd, -9)
            return self.layout_runner()(cmd, **kw)
        r, out = self.run_main(runner)
        self.assertEqual(r, 0); self.assertNotIn('in halves', out); self.assertIn('(4 layout bases) left out of the archive', out)
        self.assertFalse((self.work / 'key.applegpu_g19p').exists())
        self.assertIn('left_out\tapplegpu_g19p\tl00001\n', (self.out / 'archive.tsv').read_text())
        kill[0] = False; r, out = self.run_main(runner)
        self.assertTrue((self.work / 'key.applegpu_g19p').is_file()); self.assertNotIn('left_out', (self.out / 'archive.tsv').read_text())

    def standin_profile(self, samples=(2, 4, 8, 16)):   # R rows of the pair v + f, which the pair list names (pulling vertex shader v), with these sample counts: a stand-in each
        (self.prof / 'pso_manifest.tsv').write_text('# list\n' + ''.join(f'R\t{rkey(vs="v_b", fs="f_b", samples=n)}\n' for n in samples))

    def test_standins_are_groups_of_their_own(self):
        self.standin_profile()
        seen = []
        r, out = self.run_main(self.layout_runner(observed=seen))
        self.assertEqual(r, 0)
        self.assertIn('4 render rows: 4 stand-ins for 1 shader pairs, left out: key 0', out)
        self.assertIn('4 layout bases, 4 stand-ins (minutes)', out)
        self.assertEqual(sorted(d.name for d in (self.work / 'batches.applegpu_g19p').iterdir()), ['00001', 'l00001', 's00001'])
        s = next(json.loads(t) for t in seen if '"raster_sample_count"' in t and 'v_bp' in t)['pipeline_descriptors']['render_pipeline_descriptors']   # groups run in parallel
        self.assertEqual([(d['vertex_function_descriptor'], d['raster_sample_count'], 'vertex_descriptor' in d) for d in s],
                         [('fnd:v_bp.main0_z', n, False) for n in (2, 4, 8, 16)])   # the pulling library for the profile's near = 0, no vertex descriptor
        self.assertEqual((self.out / 'standins.tsv').read_text(), ''.join(f'v\tf\tmain0\t{n}\t0\n' for n in (2, 4, 8, 16)))
        self.assertIn('standin\t4\n', (self.out / 'archive.tsv').read_text())
        self.assertEqual((self.out / 'prebuilt.tsv').read_text(), po.stamp(CHAIN, True, (self.prof / 'shader_pairs.tsv').read_bytes()))   # the pair lists' stamp alone
        seen.clear(); self.run_main(self.layout_runner(observed=seen)); self.assertEqual(seen, [])   # unchanged: reused
        self.standin_profile((1,))   # a one-sample row of a listed pair: the pair base already
        r, out = self.run_main(self.layout_runner())
        self.assertIn('1 render rows: 0 stand-ins for 0 shader pairs', out); self.assertIn('pair base 1', out)
        self.assertFalse((self.out / 'standins.tsv').exists()); self.assertIn('standin\t0\tpair base 1\n', (self.out / 'archive.tsv').read_text())
        self.standin_profile()
        r, out = self.run_main(self.layout_runner(), '--no-standins')
        self.assertFalse((self.out / 'standins.tsv').exists()); self.assertNotIn('standin', (self.out / 'archive.tsv').read_text())
        self.assertFalse((self.work / 'batches.applegpu_g19p' / 's00001').exists())   # the groups of a longer list are removed

    def test_a_refused_standin_group_is_compiled_in_halves(self):   # GitHub issue #283 past user_locations: one stand-in metal-tt refuses costs only itself
        self.standin_profile()
        bad = lambda text: 'fnd:v_bp' in text and '"raster_sample_count": 8' in text
        r, out = self.run_main(self.layout_runner(bad))
        self.assertEqual(r, 0)
        self.assertIn('(4 stand-ins) refused by metal-tt: compiling it in halves, to leave out only the stand-ins it refuses', out)
        self.assertIn('(1 stand-ins, s00001/b/a) left out of the archive', out)
        self.assertEqual((self.work / 'key.applegpu_g19p').read_text().splitlines()[1:], ['refused\ts00001/b/a'])
        self.assertEqual((self.out / 'standins.tsv').read_text(), ''.join(f'v\tf\tmain0\t{n}\t0\n' for n in (2, 4, 16)))   # the probe asks for none the archive lacks
        r, out = self.run_main(self.layout_runner(bad))   # reused: the same file
        self.assertIn('group(s) s00001/b/a left out of the archive', out)
        self.assertEqual((self.out / 'standins.tsv').read_text(), ''.join(f'v\tf\tmain0\t{n}\t0\n' for n in (2, 4, 16)))

class IpaFallback(unittest.TestCase):
    """build_ipa.sh's own archive step with a pso_offline.py that fails: a [RED] line, no archive folder, and the build goes on (an optimization: the device builds the bases)"""

    def step(self, python, dsfx=''):   # dsfx: the device's folder suffix (devices.py), empty for the iPhone build
        lines = (REPO / 'dm/ios/tools/build_ipa.sh').read_text().splitlines()
        i = next(n for n, ln in enumerate(lines) if ln.startswith('if [ "$GFXAPI" = nvn ] && [ -n "$GPUS" ]'))
        j = next(n for n, ln in enumerate(lines) if n > i and ln.startswith('else [ "$GFXAPI" != nvn ]'))
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'bin').mkdir(); stub = Path(d) / 'bin/python3'; stub.write_text('#!/bin/sh\n' + python); stub.chmod(0o755)
            (Path(d) / 'shader_pairs.tsv').write_text('v\tf\n')
            env = dict(os.environ, PATH=f'{d}/bin:{os.environ["PATH"]}', W=d, GD=d, GAME='G', DM='dm', MSL_IOS='m', V='0', GPUS='g18p', GFXAPI='nvn', DSFX=dsfx)
            script = 'die() { echo "FAIL: $*"; exit 1; }\nt() { echo "$*"; }\nDM_PSO_IOS_MIN=\n' + '\n'.join(lines[i:j]) + f'\nfi\necho "PSO=[$PSO]"\n[ -d "$W/build/ios/pso/bundle{dsfx}" ] && echo folder\necho went on\n'
            return subprocess.run(['bash', '-c', 'set -u\n' + script], env=env, capture_output=True, text=True).stdout

    def test_failed_archive_is_a_warning(self):
        out = self.step('mkdir -p "$W/build/ios/pso/bundle"; echo half; exit 1\n')
        self.assertIn('[RED] pipeline archive: pso_offline.py failed', out); self.assertIn('PSO=[]', out); self.assertNotIn('folder', out); self.assertIn('went on', out)
        self.assertNotIn('FAIL', out)
        out = self.step('mkdir -p "$W/build/ios/pso/bundle-ipad"; echo half; exit 1\n', dsfx='-ipad')
        self.assertIn('[RED] pipeline archive: pso_offline.py failed', out); self.assertIn('PSO=[]', out); self.assertNotIn('folder', out); self.assertIn('went on', out)

    def test_made_archive_goes_into_the_app(self):
        out = self.step('mkdir -p "$W/build/ios/pso/bundle"; exit 0\n')
        self.assertNotIn('[RED]', out); self.assertIn('/build/ios/pso/bundle]', out); self.assertIn('folder', out)
        out = self.step('mkdir -p "$W/build/ios/pso/bundle-ipad"; exit 0\n', dsfx='-ipad')   # the iPad build: its own folder, the iPhone's left as it is
        self.assertNotIn('[RED]', out); self.assertIn('/build/ios/pso/bundle-ipad]', out); self.assertIn('folder', out)


class Default(unittest.TestCase):
    """Which games get an archive without DM_PSO_GPUS: build_ipa.sh's own lines, run with game.py's default form, so every profile gets one (every NVN game reads it: every
    pipeline is built through MTL4Compiler, and a profile's retired pso_mtl4 changes nothing) — g19p by default, the profile key pso_gpu's architectures when it names them (joined
    with commas) and g19p on a key the shell guard does not take — and an explicit DM_PSO_GPUS wins, also when empty. That is the iPhone build (DM_DEVICE=iphone, the default);
    the iPad build (DM_DEVICE=ipad) takes the iPad GPUs (devices.py) unless DM_PSO_GPUS names others"""

    def lines(self):
        lines = (REPO / 'dm/ios/tools/build_ipa.sh').read_text().splitlines()
        i = next(n for n, ln in enumerate(lines) if ln.startswith('PSO=; PG='))
        j = next(n for n, ln in enumerate(lines) if n > i and ln.startswith('if [ -n "${DM_PSO_GPUS+set}" ]; then GPUS='))
        dev = [ln for ln in lines if ln.startswith(('DM_DEVICE=', 'dev() {', 'DSFX=$(dev suffix)'))]   # the device (DM_DEVICE, devices.py) the GPU choice reads
        self.assertEqual(len(dev), 3)
        return 'die() { echo "FAIL: $*"; exit 1; }\nt() { echo "$*" >&2; }\n' + '\n'.join(dev + lines[i:j + 1])   # the pso_gpu read, the key's shell guard, the iPad's GPUs and the GPUS chain

    def gpus(self, profile, **env):
        with tempfile.TemporaryDirectory() as d:
            for k, v in profile.items(): Path(d, k).mkdir(); Path(d, k, 'game.tsv').write_text(v)
            e = {k: v for k, v in os.environ.items() if k not in ('DM_PSO_GPUS', 'DM_DEVICE')}
            e.update(env, DM=str(REPO / 'dm'), IOS_SOURCE=str(REPO / 'dm/ios'), DM_GAMES_DIR=d, GD=d)
            return {gid: (r.stdout, r.stderr) for gid, r in
                    ((gid, subprocess.run(['bash', '-c', self.lines() + '\necho "$GPUS"'], env=dict(e, GAME=gid),
                                          capture_output=True, text=True)) for gid in profile)}

    def test_by_profile(self):
        games = {'0100000000F0F000': 'title_id\t0100000000F0F000\npso_mtl4\ton\n',
                 '0100000000F0F001': 'title_id\t0100000000F0F001\n',
                 '0100000000F0F002': 'title_id\t0100000000F0F002\npso_mtl4\toff\n',                                             # retired: an archive all the same
                 '0100000000F0F003': 'title_id\t0100000000F0F003\npso_gpu\tapplegpu_g19p\n',
                 '0100000000F0F004': 'title_id\t0100000000F0F004\npso_gpu\tg18p   g19p\n',
                 '0100000000F0F005': 'title_id\t0100000000F0F005\npso_gpu\tnone\n',                                              # none is no token of this key
                 '0100000000F0F006': 'title_id\t0100000000F0F006\npso_gpu\tg15s g16s g17p g18p g19p\n',                          # 5 architectures: more than the key takes
                 '0100000000F0F007': 'title_id\t0100000000F0F007\npso_mtl4\toff\npso_gpu\tg18p\n'}
        r = self.gpus(games)
        self.assertEqual({k: p[0].strip() for k, p in r.items()},
                         {'0100000000F0F000': 'g19p', '0100000000F0F001': 'g19p', '0100000000F0F002': 'g19p',
                          '0100000000F0F003': 'applegpu_g19p', '0100000000F0F004': 'g18p,g19p', '0100000000F0F005': 'g19p',
                          '0100000000F0F006': 'g19p', '0100000000F0F007': 'g18p'})
        self.assertEqual({k for k, p in r.items() if 'taking g19p' in p[1]}, {'0100000000F0F005', '0100000000F0F006'})   # a key the guard rejects keeps the default, and says so
        self.assertEqual({k: p[0].strip() for k, p in self.gpus(games, DM_PSO_GPUS='g17p').items()}, {k: 'g17p' for k in games})
        self.assertEqual(self.gpus(games, DM_PSO_GPUS='none')['0100000000F0F002'][0].strip(), 'none')
        self.assertEqual(self.gpus(games, DM_PSO_GPUS='')['0100000000F0F000'][0].strip(), '')
        self.assertEqual({k: p[0].strip() for k, p in self.gpus(games, DM_DEVICE='iphone').items()},
                         {k: p[0].strip() for k, p in r.items()})   # DM_DEVICE=iphone is the default
        ipad = 'g15g,g16g,g17g'   # the iPad build: the iPad GPUs (devices.py) whatever the profile's pso_gpu, which names the iPhone's
        self.assertEqual({k: p[0].strip() for k, p in self.gpus(games, DM_DEVICE='ipad').items()}, {k: ipad for k in games})
        self.assertEqual({k: p[0].strip() for k, p in self.gpus(games, DM_DEVICE='ipad', DM_PSO_GPUS='g16g').items()}, {k: 'g16g' for k in games})   # --gpu narrows it (Beam)
        self.assertEqual(self.gpus(games, DM_DEVICE='ipad', DM_PSO_GPUS='none')['0100000000F0F003'][0].strip(), 'none')

    def test_nsp_defaults_follow_the_same_profile_gate(self):
        # Run the NSP script's actual choice block without extracting or building a game.
        script = (REPO / 'scripts/build_ipa_from_nsp.py').read_text()
        start = script.index("    gpus = ipa_gpus(args, device)")
        end = script.index("    ipa_env['DM_PSO_GPUS'] = gpus", start)
        block = '\n'.join(line[4:] for line in script[start:end].splitlines())
        block = script[script.index('def ios_gpus('):script.index('def ios_wants_pulling(')] + block   # the choice itself (ios_gpus, which the shader step shares, and ipa_gpus)
        spec = importlib.util.spec_from_file_location('devices', REPO / 'dm/ios/tools/devices.py')
        assert spec is not None and spec.loader is not None
        devices = importlib.util.module_from_spec(spec); spec.loader.exec_module(devices)
        for p4, pg, expected in [('on', '', 'g19p'), (None, '', 'g19p'), ('on', 'g18p   applegpu_g19p', 'g18p,applegpu_g19p'),
                                 ('off', '', 'g19p'), ('off', 'g18p', 'g18p')]:   # None: the profile has no pso_mtl4 row; off: retired, ignored
            for explicit, setting in [('', ''), ('g17p', ''), ('none', ''), ('', 'g16p')]:
                for device in ('iphone', 'ipad'):
                    with self.subTest(pso_mtl4=p4, pso_gpu=pg, gpu=explicit, setting=setting, device=device):
                        scope = {'args': types.SimpleNamespace(gpu=explicit), 'PSO_GPUS': setting, 'device': device, 'devices': devices,
                                 'g': types.SimpleNamespace(get={k: v for k, v in {'pso_mtl4': p4, 'pso_gpu': pg}.items() if v is not None}.get),
                                 're': re, 'BuildError': RuntimeError}
                        exec(block, scope)
                        # the iPhone: --gpu, else PSO_GPUS, else the profile's; the iPad: --gpu, else its own GPUs (PSO_GPUS and pso_gpu are the iPhone's)
                        self.assertEqual(scope['gpus'], explicit or setting or expected if device == 'iphone' else explicit or 'g15g,g16g,g17g')


class LibraryDigestMemo(unittest.TestCase):   # library_digest reads each library once per run; a rewritten library is read again
    def setUp(self):
        self.d = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, self.d)
        for name in ('v_b', 'p_b', 'q_b'): (self.d / f'{name}.metallib').write_bytes(name.encode() * 64)
        po._LIB_DIGESTS.clear(); self.addCleanup(po._LIB_DIGESTS.clear)

    def digest(self, bases):
        with mock.patch.object(po.romfs, 'open', wraps=po.romfs.open) as opened: d = po.library_digest(str(self.d), bases)
        return d, opened.call_count

    def test_a_shared_library_is_read_once_and_a_rewritten_one_again(self):
        first, reads = self.digest([('v_b', 'main0', 'p_b', 'main0')]); self.assertEqual(reads, 2)
        self.assertEqual(self.digest([('v_b', 'main0', 'p_b', 'main0')]), (first, 0))
        self.assertEqual(self.digest([('v_b', 'main0', 'q_b', 'main0')])[1], 1)   # another group: only its new library is read
        p = self.d / 'p_b.metallib'; before = p.stat().st_mtime_ns
        p.write_bytes(b'x' * p.stat().st_size); os.utime(p, ns=(before + 1000, before + 1000))   # the same size, rewritten
        again, reads = self.digest([('v_b', 'main0', 'p_b', 'main0')])
        self.assertEqual(reads, 1); self.assertNotEqual(again, first)
        po._LIB_DIGESTS.clear(); self.assertEqual(self.digest([('v_b', 'main0', 'p_b', 'main0')]), (again, 2))   # the memo gives what a fresh read gives


def cuttable_metallib(funcs):
    """A whole .metallib accepted by both pso_offline.functions/constants and dmsh_side.cut (header size, OFFT/MDSZ, public/private metadata, per-function bitcode)."""
    entries, pm, qm, code = [], b'', b'', b''
    for name, const in funcs:
        names = const if isinstance(const, tuple) else ('spvLinearTextureAlignmentOverride',) if const else ()
        cnst = struct.pack('<H', len(names)) + b''.join(n.encode() + b'\0\x35' + struct.pack('<H', 216 if n == 'dm_border_off' else 0xffff) + b'\0' for n in names)
        pbody = (tag(b'CNST', cnst) if names else b'') + b'ENDT'
        qbody = b'ENDT'
        bc = b'BC\xc0\xde' + f'<{name}>'.encode() + b'\0' * 32
        body = (tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0')
                + tag(b'OFFT', struct.pack('<QQQ', len(pm), len(qm), len(code)))
                + tag(b'MDSZ', struct.pack('<Q', len(bc))) + b'ENDT')
        entries.append(struct.pack('<I', 4 + len(body)) + body)
        pm += struct.pack('<I', len(pbody)) + pbody
        qm += struct.pack('<I', len(qbody)) + qbody
        code += bc
    fl = struct.pack('<I', len(funcs)) + b''.join(entries)
    fo = 0x58; fs = len(fl)
    po_, ps = fo + fs, len(pm)
    qo, qs = po_ + ps, len(qm)
    bo, bs = qo + qs, len(code)
    head = b'MTLB' + b'\0' * 12 + struct.pack('<Q', bo + bs) + struct.pack('<QQQQQQQQ', fo, fs, po_, ps, qo, qs, bo, bs)
    return head + fl + pm + qm + code


class ArchiveDiet(unittest.TestCase):
    """W37-1: per-batch dmsh_side.cut pruning in real_libraries, SDK 27.3 metal-tt/metal-pack flags, and first-seen vlib batch clustering in groups_of."""

    def setUp(self):
        self.t = Path(tempfile.mkdtemp()); self.addCleanup(shutil.rmtree, self.t)
        self.d = self.t / f'b-{CHAIN}'; self.d.mkdir()
        self.work = self.t / 'work'

    def test_real_libraries_prunes_multi_entry_vertex_and_fragment_libraries(self):
        v_raw = cuttable_metallib([('main0', False), ('main0_z', False)])
        f_raw = cuttable_metallib([('main0', False), ('main0_early', False), ('main0_u', False)])
        s_raw = cuttable_metallib([('main0', False)])
        (self.d / 'v_bp.metallib').write_bytes(v_raw)
        (self.d / 'f_b.metallib').write_bytes(f_raw)
        (self.d / 's_b.metallib').write_bytes(s_raw)
        # Prune vertex main0+main0_z -> main0_z and fragment main0+main0_early+main0_u -> main0
        real = po.real_libraries(self.d, [('v_bp', 'main0_z', 'f_b', 'main0')], self.work)
        self.assertEqual(real, self.work / 'libraries')
        self.assertEqual(po.functions(real / 'v_bp.metallib'), {'main0_z': False})
        self.assertEqual(po.functions(real / 'f_b.metallib'), {'main0': False})
        self.assertLess((real / 'v_bp.metallib').stat().st_size, len(v_raw))
        self.assertLess((real / 'f_b.metallib').stat().st_size, len(f_raw))
        self.assertNotIn(b'<main0>', (real / 'v_bp.metallib').read_bytes())
        self.assertIn(b'<main0_z>', (real / 'v_bp.metallib').read_bytes())
        self.assertNotIn(b'<main0_early>', (real / 'f_b.metallib').read_bytes())
        self.assertNotIn(b'<main0_u>', (real / 'f_b.metallib').read_bytes())
        po.clear_real_libraries(self.work)
        # Keep 2 of 3 entries in f_b -> drops only main0_u; s_b (1 of 1) stays unpruned
        real = po.real_libraries(self.d, [('s_b', 'main0', 'f_b', 'main0'), ('s_b', 'main0', 'f_b', 'main0_early')], self.work)
        self.assertEqual(po.functions(real / 'f_b.metallib'), {'main0': False, 'main0_early': False})
        self.assertEqual((real / 's_b.metallib').read_bytes(), s_raw)
        po.clear_real_libraries(self.work)
        # When all entries of every referenced library are used and no cuts exist, folder returns lib_dir directly
        self.assertEqual(po.real_libraries(self.d, [('s_b', 'main0', 's_b', 'main0')], self.work), self.d)
        self.assertEqual(po.real_libraries(self.d, [('v_bp', 'main0', 's_b', 'main0'), ('v_bp', 'main0_z', 's_b', 'main0')], self.work), self.d)

    def test_real_libraries_pruning_coexists_with_needs_cut_and_romfs(self):
        # v_bp has 3 entries: main0 (border_off, direct), main0_z (border_off, needs_cut), main0_wl (unused)
        v_raw = cuttable_metallib([('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',)), ('main0_wl', False)])
        # w_bp has 2 entries: main0 (unused), main0_z (border_off, needs_cut ONLY -> w_bp.metallib not needed at all)
        w_raw = cuttable_metallib([('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))])
        f_raw = cuttable_metallib([('main0', False), ('main0_early', False)])
        (self.d / 'v_bp.metallib').write_bytes(v_raw)
        (self.d / 'w_bp.metallib').write_bytes(w_raw)
        (self.d / 'f_b.metallib').write_bytes(f_raw)
        bases = [('v_bp', 'main0', 'f_b', 'main0'), ('v_bp', 'main0_z', 'f_b', 'main0'), ('w_bp', 'main0_z', 'f_b', 'main0')]
        self.assertEqual(po.cut_entries(self.d, bases), {('v_bp', 'main0_z'), ('w_bp', 'main0_z')})
        real = po.real_libraries(self.d, bases, self.work)
        self.assertEqual(real, self.work / 'libraries')
        self.assertEqual(po.constants(real / 'v_bp.metallib'), {'main0': ('dm_border_off',)})
        self.assertEqual(po.constants(real / 'v_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        self.assertFalse((real / 'w_bp.metallib').exists(), 'cut-only library must not be materialized as an unused base library')
        self.assertEqual(po.constants(real / 'w_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        self.assertEqual(po.functions(real / 'f_b.metallib'), {'main0': False})
        # Rebinding script(self.d, bases) preserves all specialized descriptors and points to real's files
        bound = po.rebind_libraries(po.script(self.d, bases), real)
        self.assertEqual({l['label']: l['path'] for l in bound['libraries']}, {
            'v_bp': str((real / 'v_bp.metallib').resolve()),
            'v_bp@main0_z': str((real / 'v_bp@main0_z.metallib').resolve()),
            'w_bp@main0_z': str((real / 'w_bp@main0_z.metallib').resolve()),
            'f_b': str((real / 'f_b.metallib').resolve()),
        })
        self.assertEqual({s['label'] for s in bound['function_descriptors']['specialized_function_descriptors']},
                         {'v_bp.main0.host', 'v_bp.main0_z.host', 'w_bp.main0_z.host'})
        po.clear_real_libraries(self.work)
        # Same check over a packed one-file shader_lib romfs image
        self.assertTrue(po.shader_lib.pack(str(self.d), say=lambda m: None))
        real = po.real_libraries(po.shader_lib.view(str(self.d)), bases, self.work)
        self.assertEqual(po.constants(real / 'v_bp.metallib'), {'main0': ('dm_border_off',)})
        self.assertEqual(po.constants(real / 'v_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        self.assertFalse((real / 'w_bp.metallib').exists())
        self.assertEqual(po.constants(real / 'w_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
        self.assertEqual(po.functions(real / 'f_b.metallib'), {'main0': False})
        po.clear_real_libraries(self.work)

    def test_real_libraries_graceful_fallback_on_non_mtlb_and_host_libs(self):
        (self.d / 'bad_b.metallib').write_bytes(b'not-a-metallib-payload')
        (self.d / 'v_bp.metallib').write_bytes(cuttable_metallib([('main0', False), ('main0_z', False)]))
        # Non-MTLB alone in a folder: functions() fails cleanly, returns lib_dir untouched
        self.assertEqual(po.real_libraries(self.d, [('bad_b', 'main0', po.NOP_LIB, po.NOP_ENTRY)], self.work), self.d)
        # Non-MTLB alongside a pruned library: non-MTLB is kept intact while the other is pruned
        real = po.real_libraries(self.d, [('v_bp', 'main0_z', 'bad_b', 'main0')], self.work)
        self.assertEqual(real, self.work / 'libraries')
        self.assertEqual(po.functions(real / 'v_bp.metallib'), {'main0_z': False})
        self.assertEqual((real / 'bad_b.metallib').read_bytes(), b'not-a-metallib-payload')
        po.clear_real_libraries(self.work)
        # Stub MTLB (header-only, no OFFT/MDSZ) falls back cleanly when dmsh_side.cut raises ValueError
        stub = metallib([('main0', False), ('main0_z', False)])
        (self.d / 'stub_bp.metallib').write_bytes(stub)
        real = po.real_libraries(self.d, [('stub_bp', 'main0_z', 'bad_b', 'main0')], self.work)
        self.assertEqual((real / 'stub_bp.metallib').read_bytes(), stub)
        po.clear_real_libraries(self.work)

    def test_compile_archive_and_compile_batches_pass_sdk_27_3_flags(self):
        (self.d / 'v_bp.metallib').write_bytes(cuttable_metallib([('main0', False), ('main0_z', False)]))
        (self.d / 'f_b.metallib').write_bytes(cuttable_metallib([('main0', False)]))
        cmds = []
        def fake_run(cmd, **kw):
            cmd = [str(c) for c in cmd]
            cmds.append(cmd)
            Path(cmd[cmd.index('-o') + 1]).write_bytes(b'archive')
            return subprocess.CompletedProcess(cmd, 0)
        self.work.mkdir(parents=True)
        js = self.work / 'bases.mtl4-json'; js.write_text('{}')
        part = self.work / 'applegpu_g19p.mtl4a.partial'
        with mock.patch.object(po.subprocess, 'run', fake_run):
            po.compile_archive(js, part, self.work, 'applegpu_g19p', 'ios', '27.2', 1)
        tt = cmds[-1]
        self.assertEqual(tt[:8], ['xcrun', '-sdk', 'iphoneos', 'metal-tt', '-arch', 'applegpu_g19p', '-ios-version-min', '27.2'])
        self.assertTrue(tt[8].endswith('.mtl4-json'))
        self.assertEqual(tt[9:12], ['-no-pack-sources', '-no-embed-unused-generated-libraries', '-compress-resources'])
        self.assertEqual(tt[12:], ['-o', str(part)])
        self.assertNotIn('-no-pack-reflections', tt)
        self.assertNotIn('-no-keep-packing-symbols', tt)
        # compile_batches passes -compress-resources to metal-pack as well
        cmds.clear()
        bases = [('v_bp', 'main0', 'f_b', 'main0'), ('v_bp', 'main0_z', 'f_b', 'main0')]
        out_part = self.work / 'merged.mtl4a.partial'
        with mock.patch.object(po.subprocess, 'run', fake_run), contextlib.redirect_stdout(io.StringIO()):
            po.compile_batches(self.d, bases, self.work, out_part, 'applegpu_g19p', 'ios', '27.2', 'AIR-TT 1.0', 1)
        tt_cmds = [c for c in cmds if 'metal-tt' in c]
        pack_cmds = [c for c in cmds if 'metal-pack' in c]
        self.assertEqual(len(tt_cmds), 2)
        for c in tt_cmds:
            self.assertTrue(c[8].endswith('.mtl4-json'))
            self.assertEqual(c[9:12], ['-no-pack-sources', '-no-embed-unused-generated-libraries', '-compress-resources'])
            self.assertNotIn('-no-pack-reflections', c)
            self.assertNotIn('-no-keep-packing-symbols', c)
        self.assertEqual(len(pack_cmds), 1)
        pk = pack_cmds[0]
        self.assertEqual(pk[:7], ['xcrun', '-sdk', 'iphoneos', 'metal-pack', '-nthreads', '1', '-compress-resources'])
        self.assertEqual(pk[-2:], ['-o', str(out_part)])

    def test_groups_of_clusters_by_first_seen_vlib_only_when_splitting(self):
        # cluster_by_vlib preserves first-seen key order and relative order within each bucket
        self.assertEqual(po.cluster_by_vlib([('b', 1), ('a', 2), ('b', 3), ('c', 4), ('a', 5)], lambda x: x[0]),
                         [('b', 1), ('b', 3), ('a', 2), ('a', 5), ('c', 4)])
        # Interleaved bases across multiple batches -> clustered by b[0]
        interleaved = [
            ('v2_bp', 'main0', 'f1_b', 'main0'),
            ('v1_bp', 'main0', 'f2_b', 'main0'),
            ('v2_bp', 'main0', 'f3_b', 'main0'),
            ('v1_bp', 'main0', 'f4_b', 'main0'),
        ]
        g = po.groups_of(interleaved, [], 2)
        self.assertEqual([(n, b) for n, b, _ in g], [
            ('00001', [('v2_bp', 'main0', 'f1_b', 'main0'), ('v2_bp', 'main0', 'f3_b', 'main0')]),
            ('00002', [('v1_bp', 'main0', 'f2_b', 'main0'), ('v1_bp', 'main0', 'f4_b', 'main0')]),
        ])
        # Single batch (batch_size == 0 or len <= batch_size): interleaved order untouched
        self.assertEqual(po.groups_of(interleaved, [], 0), [('00001', interleaved, [])])
        self.assertEqual(po.groups_of(interleaved, [], 4), [('00001', interleaved, [])])
        # Single vlib across multiple batches: exact original order preserved
        single_vlib = [('v1_bp', f'e{i}', f'f{i}_b', 'main0') for i in range(4)]
        self.assertEqual([b for _, b, _ in po.groups_of(single_vlib, [], 2)], [single_vlib[:2], single_vlib[2:]])
        # Layouts and standins clustered by p.vert[0] when split; computes & meshes untouched
        lb = lambda v, stride: po.LayoutBase((v, 'main0'), ('p_b', 'main0'), ((0, 'Float4', 0, 16),), ((16, stride, 'PerVertex', 1),), 1, False)
        si = lambda v, samples: po.StandIn((v, 'main0'), ('p_b', 'main0'), (), (), samples, False)
        layouts = [lb('lv2_b', 16), lb('lv1_b', 20), lb('lv2_b', 24), lb('lv1_b', 28)]
        standins = [si('sv2_bp', 1), si('sv1_bp', 2), si('sv2_bp', 4), si('sv1_bp', 8)]
        computes = [('c2_b', 'main0'), ('c1_b', 'main0'), ('c2_b', 'main1'), ('c1_b', 'main1')]
        g2 = po.groups_of([], [*computes, *layouts, *standins], 5, compute_size=2, mesh_size=2, layout_size=2, standin_size=2)
        by_name = {n: c for n, _, c in g2}
        self.assertEqual(by_name['c00001'], computes[:2])   # computes not clustered
        self.assertEqual(by_name['c00002'], computes[2:])
        self.assertEqual(by_name['l00001'], [layouts[0], layouts[2]])
        self.assertEqual(by_name['l00002'], [layouts[1], layouts[3]])
        self.assertEqual(by_name['s00001'], [standins[0], standins[2]])
        self.assertEqual(by_name['s00002'], [standins[1], standins[3]])
        # Single layout/standin batch leaves order untouched
        g3 = po.groups_of([], [*layouts, *standins], 5, layout_size=4, standin_size=0)
        self.assertEqual({n: c for n, _, c in g3}, {'l00001': layouts, 's00001': standins})



class PrewarmSubsetReuse(unittest.TestCase):
    """Upstream #4119 (f4f039da72): Mac prewarm batch subset reuse on removed pipelines."""

    def setUp(self):
        self.td = tempfile.TemporaryDirectory()
        root = Path(self.td.name)
        self.export_dir = root / 'export'
        self.out = root / 'out'
        self.work = root / 'work'
        self.lib_dir = root / 'msl'
        for d in (self.export_dir, self.out, self.work, self.lib_dir):
            d.mkdir(parents=True, exist_ok=True)
        self.tt_calls = []
        self.tt_fail = ()
        self.compiler = 'Apple metal version 32023.928'
        lib_bytes = b'MTLB' + b'0' * 32
        self.lib_hash = hashlib.sha256(lib_bytes).hexdigest().upper()
        (self.lib_dir / f'{self.lib_hash}.metallib').write_bytes(lib_bytes)

    def tearDown(self):
        self.td.cleanup()

    def _make_doc(self, size=10):
        pipes = []
        for i in range(size):
            fn_label = f'fn{i:02d}'
            pipes.append({
                'key': f'{0x10 + i:016x}',
                'kind': 'render_pipeline_descriptors',
                'desc': {
                    'label': f'p{i:02d}',
                    'vertex_function_descriptor': f'fnd:{fn_label}',
                    'fragment_function_descriptor': 'fnd:frag0',
                },
            })
        lfns = [{'label': 'frag0', 'library': f'lib:{self.lib_hash}', 'name': 'frag_main'}]
        for i in range(size):
            lfns.append({'label': f'fn{i:02d}', 'library': f'lib:{self.lib_hash}', 'name': f'vert_{i:02d}'})
        return {
            'libraries': [{'label': self.lib_hash, 'path': f'{self.lib_hash}.metallib'}],
            'function_descriptors': {'library_function_descriptors': lfns},
            'pipelines': pipes,
        }

    def _fake_compile_batch(self, config, entries, dst, work, arch, platform, osmin, lib_dir, sparse_out=None):
        labels = [e['desc']['label'] for e in entries]
        self.tt_calls.append((arch, labels))
        Path(dst).write_bytes(b'MTL4A:' + arch.encode() + b':' + ','.join(labels).encode())
        return [(i, e['kind'], 'simulated fail') for i, e in po.prewarm_positions(entries) if e['desc']['label'] in self.tt_fail]

    def partial_build(self, doc, gpu='applegpu_g16g', size=10):
        (self.export_dir / 'prewarm_export.json').write_bytes(json.dumps(doc).encode())
        (self.export_dir / 'prewarm.tsv').write_text('version\t1\n', encoding='utf-8')
        archs = [po.arch_name(g) for g in gpu.split(',')]
        self.tt_calls.clear()
        with mock.patch.object(po, 'compile_prewarm_batch', side_effect=self._fake_compile_batch):
            po.prewarm_compile(self.export_dir, self.out, archs, 'macos', '27.2', self.compiler, self.work, self.lib_dir, size)
        return [label for _, labels in self.tt_calls for label in labels]

    def full_group(self, size=10):
        doc = self._make_doc(size=size)
        self.partial_build(doc, size=size)
        return doc

    def test_partial_prewarm_keeps_the_binary_but_only_publishes_current_keys(self):
        doc = self.full_group()
        archive = self.out / 'applegpu_g16g-prewarm-00.mtl4a'
        original = archive.stat().st_ino
        pipes = doc['pipelines']
        old = pipes.pop(0)
        pipes.append(dict(old, key='0000000000000100', desc=dict(old['desc'], label='new')))
        self.assertEqual(self.partial_build(doc), ['new'])
        self.assertEqual(archive.stat().st_ino, original)
        self.assertEqual(po.prewarm_index(archive.with_suffix('.keys'), 9), tuple(int(e['key'], 16) for e in pipes[:-1]))
        self.assertEqual(self.partial_build(doc), [])
        pipes[-1] = old
        self.assertEqual(self.partial_build(doc), [])
        self.assertEqual(archive.stat().st_ino, original)
        self.assertEqual(len(po.prewarm_index(archive.with_suffix('.keys'), 10)), 10)

    def test_partial_prewarm_keeps_batch_positions_when_the_new_tail_is_full(self):
        doc = self.full_group()
        pipes = doc['pipelines']
        old = pipes.pop()
        pipes.extend(dict(old, key=f'{256 + i:016x}', desc=dict(old['desc'], label=f'new{i}')) for i in range(11))
        self.assertEqual(len(self.partial_build(doc)), 11)
        def published():
            return {p.name: p.stat().st_ino for p in self.out.glob('*-prewarm-*')}
        before = published()
        self.assertEqual(self.partial_build(doc), [])
        self.assertEqual(published(), before)

    def test_partial_prewarm_populates_members_on_full_cache_hit(self):
        doc = self.full_group()
        members = self.work / 'prewarm/applegpu_g16g/batch-00.members'
        members.unlink()
        self.assertEqual(self.partial_build(doc), [])
        self.assertTrue(members.is_file())
        doc['pipelines'].pop()
        self.assertEqual(self.partial_build(doc), [])

    def test_partial_prewarm_does_not_rehash_valid_members_on_unchanged_repeat(self):
        doc = self.full_group()
        with mock.patch.object(po, 'prewarm_member_digest') as digest:
            self.assertEqual(self.partial_build(doc), [])
            digest.assert_not_called()

    def test_partial_prewarm_refreshes_members_when_host_keys_change_with_same_metal_batch(self):
        doc = self.full_group()
        for i, e in enumerate(doc['pipelines']):
            e['key'] = f'{0x1000 + i:016x}'
        self.assertEqual(self.partial_build(doc), [])
        doc['pipelines'].pop(0)
        self.assertEqual(self.partial_build(doc), [])
        self.assertEqual(po.prewarm_index(self.out / 'applegpu_g16g-prewarm-00.keys', 9),
                         tuple(int(e['key'], 16) for e in doc['pipelines']))

    def test_partial_prewarm_rechecks_inputs_and_compacts_sparse_archives(self):
        doc = self.full_group()
        pipes = doc['pipelines']
        pipes.pop(0)
        self.assertEqual(self.partial_build(doc), [])
        pipes[0]['desc']['label'] = 'changed'
        self.assertCountEqual(self.partial_build(doc), [p['desc']['label'] for p in pipes])

    def test_partial_prewarm_recompiles_a_changed_function_with_the_same_host_key(self):
        doc = self.full_group(size=20)
        pipes = doc['pipelines']
        pipes.pop(0)
        doc['function_descriptors']['library_function_descriptors'][2]['name'] = 'other'
        self.assertEqual(self.partial_build(doc, size=20), ['p01'])
        archive = self.out / 'applegpu_g16g-prewarm-00.keys'
        self.assertEqual(po.prewarm_index(archive, 18), tuple(int(e['key'], 16) for e in pipes[1:]))
        self.assertEqual(po.prewarm_index(self.out / 'applegpu_g16g-prewarm-01.keys', 1), (0x11,))
        self.assertEqual(self.partial_build(doc, size=20), [])

    def test_partial_prewarm_rejects_incomplete_or_unverifiable_archives(self):
        self.tt_fail = ('p01',)
        doc = self.full_group()
        self.tt_fail = ()
        self.assertFalse((self.work / 'prewarm/applegpu_g16g/batch-00.members').exists())
        doc['pipelines'].pop(1)
        self.assertEqual(len(self.partial_build(doc)), 9)

    def test_partial_prewarm_rejects_an_archive_with_sparse_fallbacks(self):
        doc = self.full_group()
        key, = (self.work / 'prewarm/applegpu_g16g').glob('*.key')
        key.with_suffix('.sparse').write_text('0\trender_pipeline_descriptors\n')
        doc['pipelines'].pop()
        self.assertEqual(len(self.partial_build(doc)), 9)
        self.assertEqual(self.partial_build(doc), [])

    def test_partial_prewarm_discards_damaged_member_index(self):
        doc = self.full_group()
        doc['pipelines'].pop()
        self.assertEqual(self.partial_build(doc), [])
        index = self.work / 'prewarm/applegpu_g16g/batch-00.members'
        data = index.read_bytes()
        index.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        self.assertEqual(len(self.partial_build(doc)), 9)

    def test_partial_prewarm_does_not_project_across_gpus(self):
        doc = self.full_group()
        doc['pipelines'].pop()
        self.assertEqual(len(self.partial_build(doc, 'g16g,g17p')), 18)

    def test_partial_prewarm_survives_cancelled_update_and_tail_interrupt(self):
        doc = self.full_group()
        pipes = doc['pipelines']
        old = pipes.pop(0)
        with mock.patch.object(po, 'prewarm_compile', side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                self.partial_build(doc)
        pipes.append(dict(old, key='0000000000000100', desc=dict(old['desc'], label='new')))
        (self.export_dir / 'prewarm_export.json').write_bytes(json.dumps(doc).encode())
        with mock.patch.object(po, 'compile_prewarm_batch', side_effect=KeyboardInterrupt):
            with self.assertRaises(KeyboardInterrupt):
                po.prewarm_compile(self.export_dir, self.out, ['applegpu_g16g'], 'macos', '27.2', self.compiler, self.work, self.lib_dir, 10)
        po.clear_prewarm(self.out)
        self.assertEqual(self.partial_build(doc), ['new'])
        self.assertEqual(self.partial_build(doc), [])

    def test_partial_prewarm_rechecks_compiler_on_a_later_build(self):
        doc = self.full_group()
        doc['pipelines'].pop()
        self.assertEqual(self.partial_build(doc), [])
        self.compiler = 'another compiler'
        self.assertEqual(len(self.partial_build(doc)), 9)

    def test_partial_prewarm_cannot_shrink_past_the_original_threshold(self):
        doc = self.full_group()
        pipes = doc['pipelines']
        old = pipes.pop()
        self.assertEqual(self.partial_build(doc), [])
        pipes.pop()
        self.assertEqual(len(self.partial_build(doc)), 8)
        self.assertFalse(list((self.work / 'prewarm/applegpu_g16g').glob('*.members')))
        pipes.append(old)
        self.assertEqual(len(self.partial_build(doc)), 9)


class MemGateAndLimits(unittest.TestCase):
    """Tests for macho_offsets_ok (4 GiB / Mach-O section offset guard), MemGate RAM admission, and DM_PSO_TT_TIMEOUT_S memoization."""

    def test_macho_offsets_ok(self):
        with tempfile.TemporaryDirectory() as t:
            p = Path(t, 'ok.mtl4a')
            p.write_bytes(b'not-macho')
            self.assertTrue(po.macho_offsets_ok(p))
            empty = Path(t, 'empty.mtl4a'); empty.write_bytes(b'')
            self.assertFalse(po.macho_offsets_ok(empty))
            # Synthetic 64-bit Mach-O with LC_SEGMENT_64 __TEXT and sections: valid monotonic vs wrapped offset vs >4 GiB.
            def make_macho(sec_specs, total_size=None, fileoff=0):
                nsects = len(sec_specs)
                cmdsize = 72 + 80 * nsects
                hdr = struct.pack('<IIIIIIII', 0xFEEDFACF, 0, 0, 0, 1, cmdsize, 0, 0)
                seg_sz = (total_size - fileoff) if total_size is not None else 0
                seg = struct.pack('<II16sQQQQIIII', 0x19, cmdsize, b'__TEXT'.ljust(16, b'\0'), 0, 0, fileoff, seg_sz, 0, 0, nsects, 0)
                secs = b''.join(
                    struct.pack('<16s16sQQIIIIIIII', name.ljust(16, b'\0'), b'__TEXT'.ljust(16, b'\0'), 0, sz, off, 0, 0, 0, 0, 0, 0, 0)
                    for name, off, sz in sec_specs
                )
                return hdr + seg + secs + b'\0' * 512

            good = Path(t, 'good.mtl4a'); good.write_bytes(make_macho([(b'__s', 256, 32), (b'__s', 320, 32)]))
            self.assertTrue(po.macho_offsets_ok(good))
            wrapped = Path(t, 'wrap.mtl4a'); wrapped.write_bytes(make_macho([(b'__s', 320, 32), (b'__s', 256, 32)]))
            self.assertFalse(po.macho_offsets_ok(wrapped))
            oob = Path(t, 'oob.mtl4a'); oob.write_bytes(make_macho([(b'__s', 256, 4096)]))
            self.assertFalse(po.macho_offsets_ok(oob))
            # Sparse >4 GiB (5.5 GiB) 64-bit Mach-O: GPU code sections < 4 GiB, trailing __metallib starts < 4 GiB with 64-bit size -> valid.
            hi_total = (5 << 30) + (512 << 20)
            hi_ok = Path(t, 'hi_ok.mtl4a')
            with hi_ok.open('wb') as f:
                f.write(make_macho([
                    (b'__reflection', 0x100000, 0x1000000),
                    (b'__vertex', 0x1100000, 0x30000000),
                    (b'__fragment', 0x31100000, 0x40000000),
                    (b'__compute', 0x71100000, 0x05000000),
                    (b'__metallib', 0x80000000, hi_total - 0x80000000),
                ], total_size=hi_total, fileoff=0x100000))
                f.truncate(hi_total)
            self.assertTrue(po.macho_offsets_ok(hi_ok))
            # Sparse >4 GiB 64-bit Mach-O where non-__metallib __fragment crosses 4 GiB (AIR_OBJECT 32-bit overflow) -> rejected.
            hi_bad_code = Path(t, 'hi_bad_code.mtl4a')
            with hi_bad_code.open('wb') as f:
                f.write(make_macho([
                    (b'__vertex', 0x100000, 0x80000000),
                    (b'__fragment', 0x80100000, 0x90000000),
                ], total_size=hi_total, fileoff=0x100000))
                f.truncate(hi_total)
            self.assertFalse(po.macho_offsets_ok(hi_bad_code))
            # Sparse >=4 GiB 32-bit FAT_MAGIC container (fat_arch offsets/sizes are 32-bit) -> rejected.
            fat32_big = Path(t, 'fat32_big.mtl4a')
            with fat32_big.open('wb') as f:
                f.write(struct.pack('>II', 0xCAFEBABE, 1) + struct.pack('>IIIII', 0, 0, 4096, 4096, 12))
                f.truncate(po.ARCHIVE_MAX_BYTES)
            self.assertFalse(po.macho_offsets_ok(fat32_big))

    def test_mem_gate_bounds_concurrency_never_starves_and_calibrates(self):
        import threading
        gate = po.MemGate(budget_mb=300.0, floor_mb=160.0, per_mb=5632.0)
        # Single oversized job still runs when idle.
        ran = gate.run(1024 * 1024, lambda: 'big-ok')
        self.assertEqual(ran, 'big-ok')
        # Two 160 MB jobs exceed 300 MB budget -> must serialize (max concurrent == 1).
        live, max_live = 0, 0
        lock = threading.Lock()
        def work():
            nonlocal live, max_live
            with lock:
                live += 1
                max_live = max(max_live, live)
            po.time.sleep(0.03)
            with lock:
                live -= 1
            return True
        with po.concurrent.futures.ThreadPoolExecutor(3) as pool:
            res = [f.result() for f in [pool.submit(gate.run, 1024, work) for _ in range(3)]]
        self.assertEqual(res, [True, True, True])
        self.assertEqual(max_live, 1)
        # Calibration upward when observed child RSS exceeds estimate.
        def overshoot_floor():
            po._TT_PEAK.mb = 250.0
            return 'ok'
        gate.run(1024, overshoot_floor)
        self.assertEqual(gate.floor_mb, 250.0)
        def overshoot_slope():
            po._TT_PEAK.mb = 8000.0
            return 'ok'
        gate.run(1048576, overshoot_slope)
        self.assertAlmostEqual(gate.per_mb, 8000.0)

    def test_timeout_refusal_memoizes_and_retries_when_raised(self):
        with tempfile.TemporaryDirectory() as t:
            root = Path(t)
            lib = root / f'b-{CHAIN}'; lib.mkdir()
            (lib / 'c_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0', 'stage': 'cs'}))
            (lib / 'c_b.metallib').write_bytes(metallib([('main0', False)]))
            work = root / 'batch'
            calls = []
            def fake_run(cmd, **kw):
                calls.append(kw.get('timeout'))
                if kw.get('timeout') and kw['timeout'] <= 10:
                    raise subprocess.TimeoutExpired(cmd, kw['timeout'])
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b'ok-archive')
                return subprocess.CompletedProcess(cmd, 0)
            with mock.patch.object(po.subprocess, 'run', fake_run):
                with mock.patch.dict(os.environ, {'DM_PSO_TT_TIMEOUT_S': '10'}):
                    with self.assertRaises(po.Refused) as cm:
                        po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')], keep_refusal=True)
                    self.assertEqual(cm.exception.timeout_s, 10.0)
                    rf = work / 'refused.applegpu_g19p'
                    self.assertIn('\ttimeout=10', rf.read_text())
                    # Same or lower timeout skips metal-tt via memoized timeout refusal.
                    with self.assertRaises(po.Refused):
                        po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')], keep_refusal=True)
                    self.assertEqual(len(calls), 1)
                # Raising DM_PSO_TT_TIMEOUT_S retries and compiles cleanly.
                with mock.patch.dict(os.environ, {'DM_PSO_TT_TIMEOUT_S': '30'}):
                    dst, reused = po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')], keep_refusal=True)
                    self.assertFalse(reused)
                    self.assertEqual(dst.read_bytes(), b'ok-archive')
                    self.assertEqual(calls, [10.0, 30.0])


class MetadataMemoAndMemGateTests(unittest.TestCase):
    """Task 2 tests: MemGate default per_mb=256.0, metadata memoization & stat invalidation, preload_library_index, and fast write_script."""

    def tearDown(self):
        po._LIB_DIGESTS.clear()
        if hasattr(po, 'clear_metadata_caches'):
            po.clear_metadata_caches()

    def test_mem_gate_default_per_mb_allows_parallel_base_batches(self):
        import threading
        gate = po.MemGate(budget_mb=20000.0)
        self.assertEqual(gate.per_mb, 256.0)
        self.assertEqual(gate.floor_mb, 160.0)
        live, max_live = 0, 0
        lock = threading.Lock()
        barrier = threading.Barrier(5, timeout=2.0)

        def work():
            nonlocal live, max_live
            with lock:
                live += 1
                max_live = max(max_live, live)
            try:
                barrier.wait()
            except threading.BrokenBarrierError:
                pass
            po.time.sleep(0.02)
            with lock:
                live -= 1
            return True

        with po.concurrent.futures.ThreadPoolExecutor(5) as pool:
            res = [f.result() for f in [pool.submit(gate.run, 8 * 1024 * 1024, work) for _ in range(5)]]
        self.assertEqual(res, [True] * 5)
        self.assertGreaterEqual(max_live, 4)

        tight = po.MemGate(budget_mb=3000.0)
        live2, max_live2 = 0, 0

        def work2():
            nonlocal live2, max_live2
            with lock:
                live2 += 1
                max_live2 = max(max_live2, live2)
            po.time.sleep(0.02)
            with lock:
                live2 -= 1
            return True

        with po.concurrent.futures.ThreadPoolExecutor(3) as pool:
            res2 = [f.result() for f in [pool.submit(tight.run, 8 * 1024 * 1024, work2) for _ in range(3)]]
        self.assertEqual(res2, [True] * 3)
        self.assertEqual(max_live2, 1)

    def test_metadata_memoization_and_stat_invalidation(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            p = d / 'v_b.metallib'
            raw1 = metallib([('main0', ('dm_border_off',))]) + b'air.vertex_output user(locn1)'
            p.write_bytes(raw1)
            rj = d / 'v_b.json'
            rj.write_text(json.dumps({'chain': CHAIN, 'entry': 'main0'}))
            bad = d / 'bad_b.metallib'
            bad.write_bytes(b'not-a-metallib')

            with mock.patch.object(po.romfs, 'open', wraps=po.romfs.open) as opened:
                c1 = po.constants(p)
                c2 = po.constants(p)
                self.assertEqual(c1, {'main0': ('dm_border_off',)})
                self.assertEqual(c2, c1)
                self.assertEqual(opened.call_count, 1)

                u1 = po.user_locations(p)
                u2 = po.user_locations(p)
                self.assertEqual(u1, {1})
                self.assertEqual(u2, {1})
                self.assertEqual(opened.call_count, 2)

                j1 = po._read_reflection(d, 'v_b.json')
                j2 = po._read_reflection(d, 'v_b.json')
                self.assertEqual(j1, {'chain': CHAIN, 'entry': 'main0'})
                self.assertEqual(j2, j1)
                self.assertEqual(opened.call_count, 3)

            with self.assertRaises(ValueError):
                po.constants(bad)

            # In-place rewrite + mtime bump must invalidate all three caches.
            st_p = p.stat()
            p.write_bytes(metallib([('main1', ())]) + b'air.vertex_output user(locn4)')
            os.utime(p, ns=(st_p.st_mtime_ns + 5000, st_p.st_mtime_ns + 5000))
            st_j = rj.stat()
            rj.write_text(json.dumps({'chain': CHAIN, 'entry': 'main1'}))
            os.utime(rj, ns=(st_j.st_mtime_ns + 5000, st_j.st_mtime_ns + 5000))
            self.assertEqual(po.constants(p), {'main1': ()})
            self.assertEqual(po.user_locations(p), {4})
            self.assertEqual(po._read_reflection(d, 'v_b.json'), {'chain': CHAIN, 'entry': 'main1'})

    def test_preload_library_index_preserves_function_order_and_populates_caches(self):
        import nx18_fast
        if not nx18_fast.available():
            self.skipTest('nx18-fast binary not built')
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            d = root / f'b-{CHAIN}'
            d.mkdir()
            (d / 'v_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'z_first', 'entry_z': 'a_second', 'vertex_inputs': []}))
            (d / 'v_b.metallib').write_bytes(
                metallib([('z_first', ('dm_border_off',)), ('a_second', ('dm_border_off',))])
                + b'air.vertex_output user(locn3)'
            )
            (d / 'f_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0'}))
            (d / 'f_b.metallib').write_bytes(metallib([('main0', False)]) + b'air.fragment_input user(locn3)')
            self.assertTrue(po.shader_lib.pack(str(d)))
            img = po.shader_lib.view(str(d))

            po.clear_metadata_caches()
            po._LIB_DIGESTS.clear()
            self.assertTrue(po.preload_library_index(img))
            with mock.patch.object(po.romfs, 'open', wraps=po.romfs.open) as opened:
                bases, rest, _ = po.plan(img, CHAIN, [('v', 'f')], True)
                self.assertEqual(bases, [('v_b', 'a_second', 'f_b', 'main0')])
                self.assertEqual(rest, [])
                vc = po.constants(img / 'v_b.metallib')
                self.assertEqual(list(vc.keys()), ['z_first', 'a_second'])
                self.assertFalse(po.needs_cut(vc, 'z_first'))
                self.assertTrue(po.needs_cut(vc, 'a_second'))
                self.assertEqual(po.cut_entries(img, bases), {('v_b', 'a_second')})
                self.assertEqual(po.user_locations(img / 'v_b.metallib'), {3})
                self.assertTrue(po.library_digest(img, bases))
                self.assertEqual(opened.call_count, 0)

    def test_library_digest_fast_path_populates_lib_digests_cache(self):
        import nx18_fast
        if not nx18_fast.available():
            self.skipTest('nx18-fast binary not built')
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            names = [f's{i:02d}_b' for i in range(36)]
            for n in names:
                (d / f'{n}.metallib').write_bytes(metallib([('main0', False)]) + n.encode())
            po._LIB_DIGESTS.clear()
            all_computes = [(n, 'main0') for n in names]
            po.library_digest(str(d), [], all_computes)
            with mock.patch.object(po.romfs, 'open', wraps=po.romfs.open) as opened:
                sub = po.library_digest(str(d), [], all_computes[:16])
                self.assertTrue(sub)
                self.assertEqual(opened.call_count, 0)

    def test_write_script_skips_disk_write_when_unchanged(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / 'bases.mtl4-json'
            cfg = {'libraries': [], 'function_descriptors': {'library_function_descriptors': []}, 'pipeline_descriptors': {'render_pipeline_descriptors': []}}
            po.write_script(p, cfg)
            before = p.stat().st_mtime_ns
            po.time.sleep(0.02)
            with mock.patch.object(po.os, 'replace', wraps=po.os.replace) as repl, \
                    mock.patch.object(po.filecmp, 'cmp', wraps=po.filecmp.cmp) as cmp_fn:
                po.write_script(p, cfg)
                self.assertEqual(repl.call_count, 0)
                self.assertEqual(cmp_fn.call_count, 0)
            self.assertEqual(p.stat().st_mtime_ns, before)


class AdaptiveBatchScratchAndSharedCacheTests(unittest.TestCase):
    """Task 4 tests: effective_compute_batch, bounded scratch sizing, pool_dir reuse, cache-hit script skip, and shared PSO batch cache."""

    def tearDown(self):
        po._LIB_DIGESTS.clear()
        po.clear_metadata_caches()

    def test_effective_compute_batch_scaling(self):
        self.assertEqual(po.effective_compute_batch(0, 8), 16)
        self.assertEqual(po.effective_compute_batch(28, 8), 16)
        self.assertEqual(po.effective_compute_batch(233, 8), 16)
        self.assertEqual(po.effective_compute_batch(2934, 8), 96)
        self.assertEqual(po.effective_compute_batch(14797, 8), 128)

    def test_pso_scratch_est_bytes_bounded(self):
        est = po._pso_scratch_est_bytes(n_libs=14797, max_workers=8, max_batch_items=128, total_pipelines=14797)
        self.assertGreater(est, 1 << 30)
        self.assertLess(est, 5 << 30)

    def test_real_libraries_reuses_pool_dir_directly_when_uncut_and_unpruned(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / f'b-{CHAIN}'
            lib.mkdir()
            pool = root / 'pool'
            pool.mkdir()
            work = root / 'batch'
            work.mkdir()
            one = metallib([('main0', False)])
            two = cuttable_metallib([('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',))])
            (lib / 's_b.metallib').write_bytes(one)
            (lib / 'v_bp.metallib').write_bytes(two)
            (pool / 's_b.metallib').write_bytes(one)
            (pool / 'v_bp.metallib').write_bytes(two)

            # Uncut, unpruned single-entry library -> returns pool directly without creating work/libraries.
            real = po.real_libraries(lib, [('s_b', 'main0', 's_b', 'main0')], work, pool_dir=pool)
            self.assertEqual(real, pool)
            self.assertFalse((work / 'libraries').exists())

            # Multi-entry library needing cut -> stages into work/libraries, symlinking unpruned from pool.
            real2 = po.real_libraries(lib, [('v_bp', 'main0_z', 's_b', 'main0')], work, pool_dir=pool)
            self.assertEqual(real2, work / 'libraries')
            self.assertTrue((real2 / 's_b.metallib').is_symlink())
            self.assertEqual((real2 / 's_b.metallib').resolve(), (pool / 's_b.metallib').resolve())
            self.assertTrue((real2 / 'v_bp@main0_z.metallib').is_file())
            po.clear_real_libraries(work)

    def test_compile_batch_cache_hit_skips_rewriting_existing_script(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / f'b-{CHAIN}'
            lib.mkdir()
            (lib / 'c_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0', 'stage': 'cs'}))
            (lib / 'c_b.metallib').write_bytes(metallib([('main0', False)]))
            work = root / 'batch'

            def fake_run(cmd, **kw):
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b'compiled-archive')
                return subprocess.CompletedProcess(cmd, 0)

            with mock.patch.object(po.subprocess, 'run', fake_run):
                dst1, reused1 = po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')])
                self.assertFalse(reused1)
                self.assertTrue((work / 'bases.mtl4-json').is_file())
                with mock.patch.object(po, 'write_script', wraps=po.write_script) as ws:
                    dst2, reused2 = po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')])
                    self.assertTrue(reused2)
                    self.assertEqual(dst1, dst2)
                    self.assertEqual(ws.call_count, 0)

    def test_compile_batches_shared_pso_cache_reuses_across_clean_work_dirs_and_isolates_mock_default(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / f'b-{CHAIN}'
            lib.mkdir()
            prof = root / 'prof' / '0100000000001000'
            prof.mkdir(parents=True)
            (prof / 'game.tsv').write_text('depth_mode\tgl\n')
            (prof / 'shader_pairs.tsv').write_text('# pairs\nv\tf\n')
            (prof / 'shader_map.tsv').write_text('p\ti\tstage\tkey\ts\ncs\t0\tcompute\tk\tx\n')
            for name, stage in (('v_b', 'vs'), ('f_b', 'fs'), ('k_b', 'cs')):
                (lib / f'{name}.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0', 'stage': stage, 'vertex_inputs': []}))
                (lib / f'{name}.metallib').write_bytes(metallib([('main0', False)]))

            tt_calls = []

            def fake_run(cmd, **kw):
                cmd = [str(c) for c in cmd]
                if '-version' in cmd:
                    return subprocess.CompletedProcess(cmd, 0, stdout='AIR-TT 1.0\n')
                if 'metal-tt' in cmd:
                    tt_calls.append(cmd)
                    Path(cmd[cmd.index('-o') + 1]).write_bytes(b'piece-' + str(len(tt_calls)).encode())
                    return subprocess.CompletedProcess(cmd, 0)
                if 'metal-pack' in cmd:
                    Path(cmd[cmd.index('-o') + 1]).write_bytes(b'merged-archive')
                    return subprocess.CompletedProcess(cmd, 0)
                return subprocess.CompletedProcess(cmd, 0)

            # Without DM_SHARED_BUILD_CACHE in env and with subprocess.run mocked, shared cache must stay disabled.
            env_no_sc = {k: v for k, v in os.environ.items() if k != 'DM_SHARED_BUILD_CACHE'}
            with mock.patch.dict(os.environ, env_no_sc, clear=True), mock.patch.object(po.subprocess, 'run', fake_run):
                self.assertFalse(po._shared_cache_allowed())

            # With explicit DM_SHARED_BUILD_CACHE temp folder, clean work2 reuses batches with 0 metal-tt calls.
            cache_dir = root / 'shared_cache'
            env_sc = dict(env_no_sc, DM_GAMES_DIR=str(prof.parent), DM_SHARED_BUILD_CACHE=str(cache_dir))
            with mock.patch.dict(os.environ, env_sc, clear=True), mock.patch.object(po.subprocess, 'run', fake_run), \
                    contextlib.redirect_stdout(io.StringIO()):
                po.main(['--game', '0100000000001000', '--msl', str(lib), '--out', str(root / 'out1'), '--work', str(root / 'work1'), '--os-min', '27.2'])
                self.assertEqual(len(tt_calls), 2)
                tt_calls.clear()
                po.main(['--game', '0100000000001000', '--msl', str(lib), '--out', str(root / 'out2'), '--work', str(root / 'work2'), '--os-min', '27.2'])
                self.assertEqual(len(tt_calls), 0)
                self.assertTrue((root / 'out2' / 'applegpu_g19p.mtl4a').is_file())

    def test_compile_batches_phase_a_skips_pool_extraction_when_all_cached(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / f'b-{CHAIN}'
            lib.mkdir()
            (lib / 'v_b.metallib').write_bytes(metallib([('main0', False)]))
            (lib / 'f_b.metallib').write_bytes(metallib([('main0', False)]))
            work = root / 'work'
            bases = [('v_b', 'main0', 'f_b', 'main0')]

            def fake_run(cmd, **kw):
                cmd = [str(c) for c in cmd]
                Path(cmd[cmd.index('-o') + 1]).write_bytes(b'piece')
                return subprocess.CompletedProcess(cmd, 0)

            with mock.patch.object(po.subprocess, 'run', fake_run), contextlib.redirect_stdout(io.StringIO()):
                po.compile_batches(lib, bases, work, work / 'out.partial', 'applegpu_g19p', 'ios', '27.2', 'T', 1)
                with mock.patch.object(po, 'materialize_library_pool', wraps=po.materialize_library_pool) as mat:
                    po.compile_batches(lib, bases, work, work / 'out2.partial', 'applegpu_g19p', 'ios', '27.2', 'T', 1)
                    self.assertEqual(mat.call_count, 0)

    def test_staged_compile_batch_checks_work_free_space_when_scratch_has_room(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / f'b-{CHAIN}'
            lib.mkdir()
            (lib / 'c_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0', 'stage': 'cs'}))
            (lib / 'c_b.metallib').write_bytes(metallib([('main0', False)]))
            work = root / 'ext_work'
            scratch = root / 'fast_scratch'
            work.mkdir()
            scratch.mkdir()
            calls = []

            def fake_run(cmd, **kw):
                calls.append(cmd)
                return subprocess.CompletedProcess(cmd, 0)

            def fake_free(path):
                return (100 << 20) if str(Path(path).resolve()).startswith(str(work.resolve())) else (100 << 30)

            with mock.patch.object(po.subprocess, 'run', fake_run), \
                    mock.patch.object(po.vol_space, 'free_bytes', side_effect=fake_free):
                with self.assertRaises(SystemExit) as cm:
                    po.compile_batch(lib, [], work, 'applegpu_g19p', 'ios', '27.2', 'T', [('c_b', 'main0')], scratch_dir=scratch)
                self.assertIn('free', str(cm.exception))
                self.assertEqual(calls, [])


class PrepareXcodeProgressTests(unittest.TestCase):
    """Task 5 tests: PrepareXcodeWatch and IpaWatch background pso_offline.log progress tracking."""

    def test_prepare_xcode_watch_tracks_batches_multi_arch_and_halves(self):
        import sys
        scripts_dir = str(REPO / 'scripts')
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import importlib
        build = importlib.import_module('build_ipa_from_nsp')

        updates = []
        said = []

        class FakeProg:
            def set(self, **kw):
                updates.append(kw)

        watch = build.PrepareXcodeWatch(prog=FakeProg(), say_fn=said.append)
        lines = [
            '[22:02:40] generate Gen/ (host sources, embedded modules, tables)',
            '[22:02:45] pipeline archive for g15g,g16g (metal-tt; minutes when its inputs changed)',
            '[22:03:00] pso_offline: applegpu_g15g: batch 1/3: 64 layout bases, compiling or checking cache',
            '[22:03:00] pso_offline: applegpu_g15g: batch 2/3: 64 layout bases, compiling or checking cache',
            '[22:03:00] pso_offline: applegpu_g15g: batch 3/3: 64 layout bases, compiling or checking cache',
            '[22:03:05] pso_offline: applegpu_g15g: batch 3/3: ready (reused)',
            '[22:03:06] pso_offline: applegpu_g15g: batch 2/3: ready (compiled)',
            '[22:03:07] pso_offline: applegpu_g15g: batch 2/3: ready (compiled)',   # halved sub-batch duplicate
            '[22:03:08] pso_offline: applegpu_g15g: batch 1/3: ready (compiled)',
            '[22:03:09] pso_offline: applegpu_g15g: merging 3 batches',
            '[22:03:15] pso_offline: applegpu_g16g: batch 1/2: 128 compute pipelines, compiling or checking cache',
            '[22:03:16] pso_offline: applegpu_g16g: batch 1/2: ready (compiled)',
            '[22:03:17] pso_offline: applegpu_g16g: batch 2/2: ready (reused)',
            '[22:03:18] [RED] pipeline archive: pso_offline.py failed (test)',
            '[22:03:19] Xcode project: /tmp/DmIOS.xcodeproj',
        ]
        for ln in lines:
            watch.line(ln)

        self.assertEqual(said, ['[RED] pipeline archive: pso_offline.py failed (test)'])
        g15 = [u for u in updates if u.get('step') == 'pipeline archive (applegpu_g15g)']
        self.assertTrue(g15)
        self.assertTrue(all(u.get('unit') == 'batches' and u.get('total') == 3 for u in g15))
        self.assertEqual([u['done'] for u in g15 if 'done' in u][-4:], [1, 2, 2, 3])
        self.assertTrue(all(u['done'] <= u['total'] for u in g15 if 'done' in u))
        merge_ev = [u for u in updates if u.get('step') == 'merging archive (applegpu_g15g)']
        self.assertEqual(len(merge_ev), 1)
        g16 = [u for u in updates if u.get('step') == 'pipeline archive (applegpu_g16g)']
        self.assertEqual([u['done'] for u in g16 if 'done' in u], [0, 1, 2])
        self.assertTrue(all(u.get('total') == 2 for u in g16))
        self.assertEqual(updates[-1].get('step'), 'finishing Xcode project')

    def test_ipa_watch_tails_pso_offline_log_after_xcodebuild_succeeds(self):
        import sys
        scripts_dir = str(REPO / 'scripts')
        if scripts_dir not in sys.path:
            sys.path.insert(0, scripts_dir)
        import importlib
        build = importlib.import_module('build_ipa_from_nsp')

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            w = root / 'ipa'
            o = w / 'build' / 'ios' / 'pkg'
            o.mkdir(parents=True)
            watch = build.IpaWatch(REPO, w, root / 'out.ipa', 'iphone')
            watch.state = 'xcode'
            watch.t = 0
            (o / 'build.log').write_text('CompileC a.o a.c\n** BUILD SUCCEEDED **\n', encoding='utf-8')
            (o / 'pso_offline.log').write_text(
                'pso_offline: applegpu_g19p: batch 1/4: 128 compute pipelines, compiling or checking cache\n'
                'pso_offline: applegpu_g19p: batch 1/4: ready (compiled)\n',
                encoding='utf-8',
            )
            r1 = watch.poll()
            self.assertIsNotNone(r1)
            self.assertEqual(r1.get('step'), 'pipeline archive (applegpu_g19p)')
            self.assertEqual(r1.get('done'), 1)
            self.assertEqual(r1.get('total'), 4)
            self.assertEqual(r1.get('unit'), 'batches')
            with (o / 'pso_offline.log').open('a', encoding='utf-8') as f:
                f.write('pso_offline: applegpu_g19p: batch 2/4: ready (reused)\n')
            r2 = watch.poll()
            self.assertIsNotNone(r2)
            self.assertEqual(r2.get('done'), 2)
            self.assertEqual(r2.get('total'), 4)


if __name__ == '__main__':
    unittest.main()
