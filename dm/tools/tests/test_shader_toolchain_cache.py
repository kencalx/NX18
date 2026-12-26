"""Compiler changes must invalidate every cache that can restore compiled shader libraries.
Exercise the builder's real key/restore functions without game files or Xcode.
"""
import ast
import collections
import concurrent.futures as cf
import contextlib
import errno
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import threading
import time
import types
from typing import Any
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/gfx/tools'
sys.path.insert(0, str(TOOLS))
import dmsh_chain  # noqa: E402
import dmsh_mtlcache  # noqa: E402
import dmsh_rewrite  # noqa: E402
import shader_cache  # noqa: E402
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs  # noqa: E402
import shader_lib  # noqa: E402

spec = importlib.util.spec_from_file_location('nsp_toolchain_cache', REPO / 'scripts/build_ipa_from_nsp.py')
assert spec and spec.loader
nsp = importlib.util.module_from_spec(spec); spec.loader.exec_module(nsp)


class ShaderCache(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.ns: dict[str, Any] = dict(hashlib=hashlib, os=os, errno=errno, json=json, re=re, threading=threading,
                       subprocess=subprocess, dmsh_chain=dmsh_chain, SPIRV_CROSS='converter',
                       SPIRV_OPT=None, SPIRV_OPT_MIN=32768, SPIRV_OPT_FLAGS=[], STAGE_DIR={},
                       XC=['--msl'], MAC_RECORD='mac flags', IOSOUT=None, TARGETS={'mac'},
                       ios_metal=types.SimpleNamespace(RECORD='ios flags'), METAL_FP='tested Metal and SDK',
                       FACTS={}, MAP_ROWS={}, MAP_CONFLICT_ROWS={}, CODE_FP='source', PROFILE_ROWS=b'', PAIRS={},
                       DUAL_WANT=set(), BF_WANT=set(), STORE=shader_cache.Store(root / 'cas.db'), out=str(root / 'out'),
                       CHAIN='test-chain', clone=shutil.copyfile, shader_rule_source=lambda name: b'',
                       STAGE='stage/test', want=set(), OUT_KEY=re.compile(r'([0-9a-f]{16})_b'), OLD_IMAGE={}, shader_lib=shader_lib, romfs=romfs, shutil=shutil,
                       STAMP_BEFORE=None, INPUTS='inputs')
        (root / 'out').mkdir()
        names = {'tool_fingerprint', 'shader_key', 'cache_path', 'cache_outputs', 'restore_cache', 'publish_cache', 'atomic_json', 'cache_meta_path',
                 'vs_pad', 'partner_inputs', 'label_dir', 'stage_dir', 'output', 'commit', 'publish_library', 'submit', 'results'}
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        self.tree = tree
        nodes: list[ast.stmt] = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name in names]
        self.assertEqual({n.name for n in nodes if isinstance(n, ast.FunctionDef)}, names)
        exec(compile(ast.Module(body=nodes, type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), self.ns)

    def digest(self):
        with mock.patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, 'same revision', '')):
            self.ns['TOOL_FP'] = self.ns['tool_fingerprint']().encode()
        return self.ns['shader_key']('key', 'shader', b'original shader')

    def test_return_to_tested_compiler_does_not_restore_override_libraries(self):
        for ios in (False, True):
            with self.subTest(ios=ios):
                ios_dir = Path(self.tmp.name) / 'ios'
                self.ns['IOSOUT'] = str(ios_dir) if ios else None
                self.ns['TARGETS'] = {'mac', 'ios'} if ios else {'mac'}
                if ios: ios_dir.mkdir(exist_ok=True)
                self.ns['METAL_FP'] = 'override Metal and SDK'
                old = self.digest()
                for target in ('mac', 'ios') if ios else ('mac',):
                    d = self.ns['cache_path'](old) + '/' + target
                    self.ns['STORE'].put(d + '/key_b.metallib', b'untested compiled library')
                    self.ns['STORE'].put(d + '/key_b.json', b'{}')
                    if target == 'mac': self.ns['STORE'].put(d + '/key_b.metal', b'MSL')
                self.assertTrue(self.ns['restore_cache']('key', old))
                self.ns['METAL_FP'] = 'tested Metal and SDK'
                self.assertFalse(self.ns['restore_cache']('key', self.digest()))

    def test_dual_source_membership_change_rejects_cached_library(self):
        for ios in (False, True):
            for listed in (False, True):
                with self.subTest(ios=ios, listed=listed):
                    self.ns['STORE'] = shader_cache.Store(Path(self.tmp.name) / f'cas-{ios}-{listed}.db')
                    self.ns['IOSOUT'] = str(Path(self.tmp.name) / 'ios') if ios else None
                    self.ns['TARGETS'] = {'mac', 'ios'} if ios else {'mac'}
                    self.ns['DUAL_WANT'] = {'key'} if listed else set()
                    old = self.digest()
                    reflection = {'stage': 'ps', 'entry_d': 'main0_d' if listed else None}
                    for directory in (self.ns['out'], self.ns['IOSOUT']) if ios else (self.ns['out'],):
                        assert directory is not None
                        output = Path(directory); output.mkdir(exist_ok=True)
                        (output / 'key_b.metal').write_text('synthetic MSL')
                        (output / 'key_b.metallib').write_bytes(b'dual' if listed else b'ordinary')
                        (output / 'key_b.json').write_text(json.dumps(reflection))
                    self.ns['publish_cache']('key', old, 'rule', 'source')
                    self.assertTrue(self.ns['restore_cache']('key', old))
                    self.assertEqual(json.loads((Path(self.ns['out']) / 'key_b.json').read_text())['entry_d'],
                                     reflection['entry_d'])
                    self.ns['DUAL_WANT'] = set() if listed else {'key'}
                    self.assertFalse(self.ns['restore_cache']('key', self.digest()),
                                     'a membership change must not restore the opposite entry-point variant')

    def test_unrelated_dual_source_changes_preserve_shader_key(self):
        original = self.digest()
        self.ns['DUAL_WANT'] = {'another-pixel'}
        self.assertEqual(self.digest(), original)
        self.ns['DUAL_WANT'] = {'key'}
        listed = self.digest()
        self.assertNotEqual(listed, original)
        self.ns['DUAL_WANT'] = {'another-pixel', 'key'}
        self.assertEqual(self.digest(), listed)
        self.ns['DUAL_WANT'] = set()
        self.assertEqual(self.digest(), original)

    def test_unchanged_compiler_reuses_key(self):
        self.assertEqual(self.digest(), self.digest())

    def test_ios_cache_restores_analysis_files_and_geometry_without_mac_libraries(self):
        self.ns.update(TARGETS={'ios'}, IOSOUT=str(Path(self.tmp.name) / 'ios'))
        mac, ios = Path(self.ns['out']), Path(self.ns['IOSOUT']); ios.mkdir()
        # Geometry's side outputs are restored; vertex and fragment side libraries are regenerated from the base MSL.
        expected = {}
        for suffix in ('_b', '_bg0', '_bg1', '_bg2', '_bg3', '_bg4', '_bgv', '_bl0', '_bl1', '_bl3'):
            for d, extensions in ((mac, ('.metal', '.json')), (ios, ('.metallib', '.json'))):
                for ext in extensions:
                    p = d / ('key' + suffix + ext)
                    if ext == '.json': self.ns['atomic_json'](str(p), {'chain': 'test-chain', 'stage': 'gs'})   # as the build writes it: a hit gives the same bytes as a build
                    else: p.write_text(suffix + ext)
                    expected[p] = p.read_bytes()
        self.ns['publish_cache']('key', 'digest', 'rule', 'source')
        for p in expected: p.unlink()
        self.assertTrue(self.ns['restore_cache']('key', 'digest'))
        self.assertEqual({p: p.read_bytes() for p in expected}, expected)
        self.assertEqual(list(mac.glob('*.metallib')), [])
        # A later dual-target run needs the missing Mac libraries, rather than accepting analysis files as a Mac hit.
        self.ns['TARGETS'] = {'mac', 'ios'}
        self.assertFalse(self.ns['restore_cache']('key', 'digest'))

    def test_reflection_json_is_written_compact(self):   # it ships in the app: no indentation or spaces (a fifth of its size)
        p = Path(self.ns['out']) / 'key_b.json'
        self.ns['atomic_json'](str(p), {'chain': 'test-chain', 'stage': 'cs', 'bindings': [{'kind': 'tex', 'name': 'é'}]})
        self.assertEqual(p.read_bytes(), '{"chain":"test-chain","stage":"cs","bindings":[{"kind":"tex","name":"é"}]}'.encode())

    def test_an_entry_pruned_during_a_restore_is_a_miss(self):   # another build sharing the cache removed it after the look at its names
        root = self.ns['cache_path']('digest')
        for name, data in (('key_b.json', b'{}'), ('key_b.metal', b'MSL'), ('key_b.metallib', b'library')): self.ns['STORE'].put(f'{root}/mac/{name}', data)
        real = self.ns['STORE'].get
        self.ns['STORE'].get = lambda name: None if name.endswith('key_b.json') else real(name)
        self.addCleanup(lambda: setattr(self.ns['STORE'], 'get', real))
        self.assertFalse(self.ns['restore_cache']('key', 'digest'))

    def test_cache_without_analysis_source_is_a_miss(self):
        self.ns.update(TARGETS={'ios'}, IOSOUT=str(Path(self.tmp.name) / 'ios'))
        root = self.ns['cache_path']('digest')
        for label in ('mac', 'ios'): self.ns['STORE'].put(f'{root}/{label}/key_b.json', b'{}')
        self.ns['STORE'].put(f'{root}/ios/key_b.metallib', b'library')
        self.assertFalse(self.ns['restore_cache']('key', 'digest'))

    def test_dual_target_cache_restores_only_requested_ios_libraries(self):
        root = self.ns['cache_path']('digest')
        for label in ('mac', 'ios'):
            self.ns['STORE'].put(f'{root}/{label}/key_b.json', b'{}')
            self.ns['STORE'].put(f'{root}/{label}/key_b.metallib', label.encode())
        self.ns['STORE'].put(f'{root}/mac/key_b.metal', b'MSL')
        self.ns.update(TARGETS={'ios'}, IOSOUT=str(Path(self.tmp.name) / 'ios'))
        Path(self.ns['IOSOUT']).mkdir()
        self.assertTrue(self.ns['restore_cache']('key', 'digest'))
        self.assertEqual((Path(self.ns['out']) / 'key_b.metal').read_text(), 'MSL')
        self.assertFalse((Path(self.ns['out']) / 'key_b.metallib').exists())

    def selected_keys(self, want, locations, pairs):
        functions: list[ast.stmt] = [n for n in self.tree.body if isinstance(n, ast.FunctionDef) and n.name == 'build_keys']
        self.assertEqual(len(functions), 1, 'the partial build needs its paired-pixel dependency selection')
        exec(compile(ast.Module(body=functions, type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), self.ns)
        return self.ns['build_keys'](want, locations, pairs)

    def test_partial_selection_adds_known_pairs_and_full_selection_keeps_every_shader(self):
        locations = {'vertex': None, 'pixel': None, 'other': None}
        pairs = {'vertex': {'pixel', 'not-in-package'}}
        self.assertEqual(self.selected_keys({'vertex'}, locations, pairs), ['pixel', 'vertex'])
        self.assertEqual(self.selected_keys(set(), locations, pairs), ['other', 'pixel', 'vertex'])

    def test_partial_cleanup_removes_dependency_outputs_before_rebuilding(self):
        vertex, pixel, other = '1' * 16, '2' * 16, '3' * 16
        locations, pairs = dict.fromkeys((vertex, pixel, other)), {vertex: {pixel}}
        self.selected_keys({vertex}, locations, pairs)
        out = Path(self.ns['out'])
        for key in locations: (out / (key + '_b.metal')).write_text('stale source')
        (out / (pixel + '_bf.metallib')).write_bytes(b'stale dependency variant')
        # Execute the real selection and cleanup block, stopping before temporary jobs or tools start.
        start = next(i for i, n in enumerate(self.tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'keys' for t in n.targets))
        end = next(i for i, n in enumerate(self.tree.body) if i > start and isinstance(n, ast.FunctionDef) and n.name == 'sweep_work')   # not the sweep of the working folders
        self.ns.update(want={vertex}, loc=locations, PAIRS=pairs, INPUTS='inputs')
        exec(compile(ast.Module(body=self.tree.body[start:end], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), self.ns)
        self.assertEqual(self.ns['want'], {vertex, pixel})
        self.assertFalse((out / (vertex + '_b.metal')).exists())
        self.assertFalse((out / (pixel + '_b.metal')).exists())
        self.assertFalse((out / (pixel + '_bf.metallib')).exists())
        self.assertEqual((out / (other + '_b.metal')).read_text(), 'stale source')

    def test_missing_paired_pixel_source_cannot_publish_a_vertex_cache_entry(self):
        out = Path(self.ns['out'])
        self.ns['PAIRS'] = {'vertex': {'available-pixel', 'missing-pixel'}}
        (out / 'available-pixel_b.metal').write_text('one dependency is present')
        (out / 'vertex_b.metal').write_text('un-padded vertex')
        (out / 'vertex_b.metallib').write_bytes(b'un-padded library')
        (out / 'vertex_b.json').write_text(json.dumps({'stage': 'vs', 'vs_pad': []}))
        self.ns['publish_cache']('vertex', 'digest', 'rule', 'source')
        self.assertFalse(self.ns['STORE'].has(self.ns['cache_meta_path']('vertex')))
        self.assertFalse(self.ns['restore_cache']('vertex', 'digest'))

    def test_vertex_only_request_retains_padding_on_subsequent_full_cache_reuse(self):
        vertex, pixel = '1' * 16, '2' * 16   # lexical order puts the vertex first; the real phase ordering must put its pixel first.
        locations, pairs = dict.fromkeys((vertex, pixel)), {vertex: {pixel}}
        keys = self.selected_keys({vertex}, locations, pairs)
        self.ns['PAIRS'] = pairs
        out, built = Path(self.ns['out']), []
        vertex_source = ('struct main0_out\n{\n    float4 value [[user(locn0)]];\n};\n'
                         'vertex main0_out main0()\n{\n    main0_out out = {};\n    return out;\n}\n')
        pixel_source = 'struct main0_in\n{\n    float4 value [[user(locn7)]];\n};\n'

        def finish_key(key):
            built.append(key)
            if key == pixel: src, refl = pixel_source, {'stage': 'ps'}
            else:
                src, padded = self.ns['vs_pad'](key, vertex_source)
                refl = {'stage': 'vs', 'vs_pad': padded}
            (out / (key + '_b.metal')).write_text(src)
            # Substitute only the Metal compiler; selection, padding, publication and restoration are the real builder functions.
            (out / (key + '_b.metallib')).write_bytes(b'compiled:' + src.encode())
            (out / (key + '_b.json')).write_text(json.dumps(refl))
            self.ns['publish_cache'](key, key + '-digest', 'rule', 'source')
            return key, 'ok', '', refl

        # the batches, then the loop that translates and finishes them (the translator and fin substituted)
        start = next(i for i, n in enumerate(self.tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'batches' for t in n.targets))
        end = next(i for i, n in enumerate(self.tree.body) if i > start and isinstance(n, ast.Try)) + 1
        work = Path(self.tmp.name) / 'work'
        def translate(batch): work.mkdir(exist_ok=True); return str(work)
        self.ns.update(cf=cf, NJ=1, BATCH=1, keys=keys, fin=lambda key, wb: finish_key(key), translate=translate, px=None)   # finished in threads (DMSH_PROCS=0)
        exec(compile(ast.Module(body=self.tree.body[start:end], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), self.ns)
        self.assertEqual(built, [pixel, vertex])
        self.assertIn('dm_pad7 [[user(locn7)]]', (out / (vertex + '_b.metal')).read_text())
        expected = {p.name: json.loads(p.read_text()) if p.suffix == '.json' else p.read_bytes() for p in out.iterdir()}
        for path in out.iterdir(): path.unlink()
        # A later full build restores the vertex before the pixel, as the cache lookup loop does.
        for key in self.selected_keys(set(), locations, pairs):
            self.assertTrue(self.ns['restore_cache'](key, key + '-digest'))
        self.assertEqual({p.name: json.loads(p.read_text()) if p.suffix == '.json' else p.read_bytes() for p in out.iterdir()}, expected)
        self.assertEqual(json.loads((out / (vertex + '_b.json')).read_text())['vs_pad'], [7])


    def test_finished_shaders_leave_the_disk_and_the_image_holds_them(self):
        # commit moves a finished shader's files into the cache's stage; output reads them back; publish_library writes the image and removes the folder and the stage
        out, a, b = Path(self.ns['out']), '1' * 16, '2' * 16
        for key in (a, b):
            (out / (key + '_b.metal')).write_text(key + ' source'); (out / (key + '_b.metallib')).write_bytes(key.encode())
        (out / (a + '_b.metal.tmp-1-2')).write_text('a write in progress')   # not a finished file: stays
        self.ns['commit'](a)
        self.assertEqual(sorted(p.name for p in out.iterdir()), sorted([a + '_b.metal.tmp-1-2', b + '_b.metal', b + '_b.metallib']))
        self.assertEqual(self.ns['output']('mac', a + '_b.metal'), (a + ' source').encode())   # from the stage
        self.assertEqual(self.ns['output']('mac', b + '_b.metal'), (b + ' source').encode())   # still on disk
        self.assertIsNone(self.ns['output']('mac', '3' * 16 + '_b.metal'))
        (out / 'inputs.tsv').write_text('game\tid\ninputs\tinputs\n')
        self.ns['publish_library']('mac')
        self.assertFalse(out.exists())
        self.assertEqual(self.ns['STORE'].names('stage/'), set())
        img = shader_lib.view(out)
        self.assertEqual(sorted(p.name for p in img.iterdir()), sorted([a + '_b.metal', a + '_b.metallib', b + '_b.metal', b + '_b.metallib', 'inputs.tsv']))
        self.assertEqual((img / (a + '_b.metallib')).read_bytes(), a.encode())

    def test_first_build_preserves_deduplication_from_staging_to_image(self):
        out = Path(self.ns['out']); payload = b'compiled library' * 1024
        names = [f'{i:016x}_b.metallib' for i in range(12)]
        for name in names:
            (out / name).write_bytes(payload)
            self.ns['commit'](name.split('_')[0])
        store = self.ns['STORE']
        self.assertEqual(store.db.execute('SELECT count(*) FROM blob').fetchone()[0], 1)
        real_get, gets = store.get, []
        def counted_get(name): gets.append(name); return real_get(name)
        with mock.patch.object(store, 'get', side_effect=counted_get):
            self.ns['publish_library']('mac')
        self.assertEqual(len(gets), 1, 'duplicate staged blobs must not be fetched more than once')
        image = romfs.Image(shader_lib.image_of(str(out)))
        self.assertEqual(len({image.entry(image.find(n))[:2] for n in names}), 1,
                         'publishing must not expand one staged blob into a copy per shader key')
        for name in names: self.assertEqual((shader_lib.view(out) / name).read_bytes(), payload)
        self.assertFalse(out.exists())
        self.assertEqual(store.names('stage/'), set())

    def test_disk_override_and_partial_build_keep_remaining_sharing(self):
        out = Path(self.ns['out']); payload = b'compiled library' * 256
        a, b, c = '1' * 16, '2' * 16, '3' * 16
        for key in (a, b, c):
            (out / f'{key}_b.metallib').write_bytes(payload)
            self.ns['commit'](key)
        (out / f'{a}_b.metallib').write_bytes(b'disk override')
        self.ns['publish_library']('mac')
        img_path = shader_lib.image_of(str(out))
        image = romfs.Image(img_path)
        self.assertEqual(image.entry(image.find(f'{b}_b.metallib'))[:2], image.entry(image.find(f'{c}_b.metallib'))[:2])
        self.assertNotEqual(image.entry(image.find(f'{a}_b.metallib'))[:2], image.entry(image.find(f'{b}_b.metallib'))[:2])
        self.assertEqual((shader_lib.view(out) / f'{a}_b.metallib').read_bytes(), b'disk override')
        out.mkdir()
        self.ns.update(want={a}, OLD_IMAGE={'mac': romfs.Path(img_path)}, STAMP_BEFORE='inputs', INPUTS='inputs')
        (out / f'{a}_b.metallib').write_bytes(b'rebuilt a'); self.ns['commit'](a)
        self.ns['publish_library']('mac')
        image = romfs.Image(img_path)
        self.assertEqual(image.entry(image.find(f'{b}_b.metallib'))[:2], image.entry(image.find(f'{c}_b.metallib'))[:2])
        self.assertEqual((shader_lib.view(out) / f'{a}_b.metallib').read_bytes(), b'rebuilt a')
        self.assertEqual((shader_lib.view(out) / f'{b}_b.metallib').read_bytes(), payload)

    def test_partial_build_keeps_the_image_less_the_keys_it_builds(self):
        out, built, kept = Path(self.ns['out']), '1' * 16, '2' * 16
        shader_lib.write({built + '_b.metal': b'old', built + '_bf.metallib': b'old variant', kept + '_b.metal': b'kept', 'inputs.tsv': b'game\tid\ninputs\told\n'},
                         shader_lib.image_of(str(out)))
        self.ns.update(want={built}, OLD_IMAGE={'mac': romfs.Path(shader_lib.image_of(str(out)))}, STAMP_BEFORE='old', INPUTS='new')
        self.assertIsNone(self.ns['output']('mac', built + '_b.metal'), 'a key this build makes has no older outputs')
        self.assertEqual(self.ns['output']('mac', kept + '_b.metal'), b'kept')
        (out / (built + '_b.metal')).write_text('new'); self.ns['commit'](built)
        self.ns['publish_library']('mac')
        img = shader_lib.view(out)
        self.assertEqual({p.name: p.read_bytes() for p in img.iterdir()}, {built + '_b.metal': b'new', kept + '_b.metal': b'kept'})   # the old variant and the stale stamp are gone

    def test_an_image_that_cannot_be_written_leaves_a_whole_folder(self):
        out, key = Path(self.ns['out']), '1' * 16
        (out / (key + '_b.metal')).write_text('source'); self.ns['commit'](key)
        self.ns['shader_lib'] = types.SimpleNamespace(image_of=shader_lib.image_of, write=mock.Mock(side_effect=OSError('No space left on device')))
        self.ns['publish_library']('mac')
        self.assertEqual((out / (key + '_b.metal')).read_text(), 'source')
        self.assertFalse(os.path.exists(shader_lib.image_of(str(out))))


class TargetSelection(unittest.TestCase):
    def test_mesh_compiles_only_requested_targets(self):
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        function = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == 'mesh_finish')
        with tempfile.TemporaryDirectory() as td:
            root = Path(td); ios = root / 'ios'; ios.mkdir()
            (root / 'vertex_b.metal').write_text('vertex source')
            (root / 'geometry_bl3.metal').write_text('geometry source')
            (root / 'geometry_bl3.json').write_text(json.dumps({'geometry': {'capture_reads': [36]}}))
            for targets in ({'mac'}, {'ios'}, {'mac', 'ios'}):
                with self.subTest(targets=targets):
                    compile_target = mock.Mock()
                    compose = mock.Mock(return_value='mesh source')
                    def output(label, name, td=td):
                        p = Path(td) / name
                        return p.read_bytes() if p.is_file() else None
                    ns: dict[str, Any] = dict(os=os, json=json, subprocess=subprocess, out=td, w=td, TARGETS=targets,
                              IOSOUT=str(ios) if 'ios' in targets else None, MESH_STATS=collections.Counter(),
                              STAGE_DIR={}, stage_dir=lambda label, td=td, ios=ios: td if label == 'mac' else str(ios),
                              MTL=types.SimpleNamespace(compile=compile_target), dmsh_mesh=types.SimpleNamespace(compose=compose),
                              dmsh_rewrite=dmsh_rewrite, output=output, commit=mock.Mock())
                    exec(compile(ast.Module(body=[function], type_ignores=[]), '<mesh targets>', 'exec'), ns)
                    ns['mesh_finish'](('vertex', 'geometry'))
                    compose.assert_called_once_with('vertex source', 'geometry source', [36])
                    self.assertEqual([call.args[0] for call in compile_target.call_args_list], [t for t in ('mac', 'ios') if t in targets])
                    self.assertEqual(ns['MESH_STATS']['built'], 1)
                    ns['commit'].assert_called_once_with(names=['vertex_geometry_m3.metallib'])   # its library staged as a shader's outputs are

    def selection(self, env):
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        start = next(i for i, n in enumerate(tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'IOSOUT' for t in n.targets))
        end = next(i for i, n in enumerate(tree.body) if i > start and isinstance(n, ast.If) and isinstance(n.test, ast.Name) and n.test.id == 'IOSOUT')
        ns = dict(os=os, sys=sys)
        with mock.patch.dict(os.environ, env, clear=True):
            exec(compile(ast.Module(body=tree.body[start:end], type_ignores=[]), '<target selection>', 'exec'), ns)
        return ns['TARGETS'], ns['IOSOUT']

    def test_defaults_and_explicit_targets(self):
        for env, targets, ios in (({}, {'mac'}, None), ({'IOSOUT': 'phone'}, {'mac', 'ios'}, 'phone'),
                                  ({'DMSH_TARGETS': 'mac', 'IOSOUT': 'phone'}, {'mac'}, None),
                                  ({'DMSH_TARGETS': 'ios', 'IOSOUT': 'phone'}, {'ios'}, 'phone')):
            with self.subTest(env=env): self.assertEqual(self.selection(env), (targets, ios))

    def test_invalid_targets(self):
        for env in ({'DMSH_TARGETS': 'ios'}, {'DMSH_TARGETS': 'other'}, {'DMSH_TARGETS': ', '}):
            with self.subTest(env=env), self.assertRaises(SystemExit): self.selection(env)

    def spirv_opt_config(self, env, which='/usr/local/bin/spirv-opt'):
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        start = next(i for i, n in enumerate(tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'SPIRV_OPT' for t in n.targets))
        end = next(i for i, n in enumerate(tree.body) if i > start and isinstance(n, ast.FunctionDef) and n.name == 'opt_spv')
        ns: dict[str, Any] = dict(os=os, shutil=types.SimpleNamespace(which=lambda name: which))
        with mock.patch.dict(os.environ, env, clear=True):
            exec(compile(ast.Module(body=tree.body[start:end], type_ignores=[]), '<spirv-opt config>', 'exec'), ns)
        return ns['SPIRV_OPT'], ns['SPIRV_OPT_FLAGS']

    def test_spirv_opt_opt_in_and_no_merge_return(self):
        opt, flags = self.spirv_opt_config({})
        self.assertIsNone(opt)
        self.assertEqual(flags, ['--vector-dce', '--eliminate-dead-code-aggressive', '--compact-ids'])
        opt, _ = self.spirv_opt_config({'SPIRV_OPT': '/custom/spirv-opt'})
        self.assertIsNone(opt)
        opt, _ = self.spirv_opt_config({'DMSH_SPIRV_OPT': '1'})
        self.assertEqual(opt, '/usr/local/bin/spirv-opt')
        opt, _ = self.spirv_opt_config({'DMSH_SPIRV_OPT': '1', 'SPIRV_OPT': '/custom/spirv-opt'})
        self.assertEqual(opt, '/custom/spirv-opt')


class StageCache(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def key(self, env, version='tested Metal', sdk='SDK build'):
        def run(cmd, **kwargs):
            text = version if 'metal' in cmd else sdk if '--show-sdk-build-version' in cmd else 'unchanged tool'
            return subprocess.CompletedProcess(cmd, 0, text, '')
        with mock.patch.object(nsp.subprocess, 'run', side_effect=run), mock.patch.dict(os.environ, env, clear=True):
            return nsp.fingerprint(*nsp.toolchain(REPO), env=env)

    def test_selected_converter_content_invalidates_reuse(self):
        converter = self.root / 'spirv-cross'; converter.write_bytes(b'converter A'); converter.chmod(0o755)
        env = dict(os.environ, SPIRV_CROSS=str(converter))
        before = self.key(env)
        converter.write_bytes(b'converter B')
        self.assertNotEqual(before, self.key(env))

    def test_actual_metal_or_sdk_change_invalidates_reuse(self):
        env = dict(os.environ)
        before = self.key(env)
        self.assertNotEqual(before, self.key(env, version='override Metal'))
        self.assertNotEqual(before, self.key(env, sdk='different SDK build'))


class MetalPrefill(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name); self.old = self.root / 'b-old'; self.old.mkdir()
        def compile_current(msl, air, lib): Path(lib).write_bytes(b'TESTED ' + Path(msl).read_bytes())
        with mock.patch.object(dmsh_mtlcache, 'compiler_id', return_value='tested compiler and SDK'):
            self.cache = dmsh_mtlcache.Cache(shader_cache.Store(self.root / 'cas.db'), {'mac': ('macosx', 'flags', compile_current)}, str(self.root))

    def earlier_libraries(self, third_identity):
        for i in range(3):
            stem = f'{i:016x}_b'; src = f'MSL {i}'.encode()
            (self.old / (stem + '.metal')).write_bytes(src)
            (self.old / ('._' + stem + '.metal')).write_bytes(b'\0\x05\x16\x07' + b'\xa0' * 4092)   # an exFAT drive's AppleDouble: no shader of its own
            (self.old / (stem + '.metallib')).write_bytes(b'TESTED ' + src if i < 2 else b'WRONG OVERRIDE LIBRARY')
            meta = {'chain_metal': 'flags', 'stage': 'ps', 'chain_compiler': self.cache.ident['mac'].hex()}
            if i == 2:
                if third_identity is None: meta.pop('chain_compiler')
                else: meta['chain_compiler'] = third_identity
            (self.old / (stem + '.json')).write_text(json.dumps(meta))

    def test_every_prefilled_library_requires_matching_compiler_identity(self):
        for identity in (None, 'other compiler'):
            with self.subTest(identity=identity):
                self.cache.store = shader_cache.Store(self.root / f'cas-{identity}.db')
                self.earlier_libraries(identity)
                self.cache.fill(str(self.old))
                result = self.root / 'result.metallib'
                self.cache.compile('mac', str(self.old / f'{2:016x}_b.metal'), str(result))
                self.assertEqual(result.read_bytes(), b'TESTED MSL 2')

    def test_matching_compiler_libraries_still_prefill(self):
        self.earlier_libraries(self.cache.ident['mac'].hex())
        (self.old / f'{2:016x}_b.metallib').write_bytes(b'TESTED MSL 2')
        self.cache.fill(str(self.old))
        self.assertEqual(self.cache.stats['mac', 'filled'], 3)

    def test_unrequested_target_is_not_sample_compiled(self):
        self.earlier_libraries(self.cache.ident['mac'].hex())
        with mock.patch.object(self.cache, '_compile') as compile_sample:
            self.cache.fill(str(self.old), targets={'ios'})
        compile_sample.assert_not_called()
        self.assertEqual(self.cache.stats['mac', 'filled'], 0)

    def test_legacy_cache_entries_cannot_restore_misclassified_libraries(self):
        src = b'MSL'; msl = self.root / 'shader.metal'; msl.write_bytes(src)
        old_ident = hashlib.sha256(b'dmsh_mtlcache 1\0flags\0tested compiler and SDK').digest()
        digest = hashlib.sha256(old_ident + b'\0' + src).hexdigest()
        self.cache.store.put(f'metallib/mac/{digest}.metallib', b'WRONG OVERRIDE LIBRARY')
        result = self.root / 'result.metallib'; self.cache.compile('mac', str(msl), str(result))
        self.assertEqual(result.read_bytes(), b'TESTED MSL')

    def test_a_library_cut_from_another_source_does_not_prefill(self):   # its .metal is the plain source, and its library came from the compile unit (dmsh_side.py)
        self.earlier_libraries(self.cache.ident['mac'].hex())
        (self.old / f'{2:016x}_b.metallib').write_bytes(b'CUT FROM ANOTHER SOURCE'); (self.old / f'{2:016x}_bx.metallib').write_bytes(b'SIDE')
        notes = self.cache.fill(str(self.old))
        self.assertEqual(self.cache.stats['mac', 'filled'], 2, notes)

    def test_a_library_cut_with_a_readable_tile_version_does_not_prefill(self):   # main0_f came from the same compile as its base (dmsh_fetch.fold)
        self.earlier_libraries(self.cache.ident['mac'].hex())
        (self.old / f'{2:016x}_b.metallib').write_bytes(b'CUT FROM ANOTHER SOURCE'); (self.old / f'{2:016x}_bf.metallib').write_bytes(b'TILE')
        notes = self.cache.fill(str(self.old))
        self.assertEqual(self.cache.stats['mac', 'filled'], 2, notes)

    def test_a_vertex_library_beside_a_pulling_or_shadow_input_library_does_not_prefill(self):   # it may be a piece of the vertex unit (dmsh_side.vs_unit), not the compile of its .metal
        for side in ('_bp', '_bv'):
            with self.subTest(side=side):
                self.cache.store = shader_cache.Store(self.root / f'cas{side}.db'); self.cache.stats.clear()
                self.earlier_libraries(self.cache.ident['mac'].hex())
                (self.old / f'{2:016x}_b.metallib').write_bytes(b'CUT FROM ANOTHER SOURCE'); (self.old / f'{2:016x}{side}.metallib').write_bytes(b'SIDE')
                notes = self.cache.fill(str(self.old))
                self.assertEqual(self.cache.stats['mac', 'filled'], 2, notes)
                (self.old / f'{2:016x}{side}.metallib').unlink()

    def test_a_cut_library_is_told_in_its_own_targets_folder(self):   # an iPhone-only build: the Mac folder holds the sources and no library that would tell
        ios = self.root / 'ios-old'; ios.mkdir()
        def compile_current(msl, air, lib): Path(lib).write_bytes(b'TESTED ' + Path(msl).read_bytes())
        with mock.patch.object(dmsh_mtlcache, 'compiler_id', return_value='tested compiler and SDK'):
            cache = dmsh_mtlcache.Cache(shader_cache.Store(self.root / 'cas-ios.db'), {'ios': ('iphoneos', 'flags', compile_current)}, str(self.root))
        for i in range(3):
            stem = f'{i:016x}_b'; src = f'MSL {i}'.encode()
            (self.old / (stem + '.metal')).write_bytes(src)
            (ios / (stem + '.metallib')).write_bytes(b'TESTED ' + src if i < 2 else b'CUT FROM ANOTHER SOURCE')
            (ios / (stem + '.json')).write_text(json.dumps({'chain_metal': 'flags', 'stage': 'vs', 'chain_compiler': cache.ident['ios'].hex()}))
        (ios / f'{2:016x}_bp.metallib').write_bytes(b'PULLING')
        notes = cache.fill(str(self.old), str(ios))
        self.assertEqual(cache.stats['ios', 'filled'], 2, notes)

    def test_a_cut_ios_base_cannot_prefill_after_packing_omits_its_pulling_library(self):
        ios = self.root / 'b-ios'; ios.mkdir()

        def compile_current(msl, air, lib):
            Path(lib).write_bytes(b'TESTED ' + Path(msl).read_bytes())

        with mock.patch.object(dmsh_mtlcache, 'compiler_id', return_value='tested compiler and SDK'):
            cache = dmsh_mtlcache.Cache(shader_cache.Store(self.root / 'cas-ios.db'), {'ios': ('iphoneos', 'flags', compile_current)}, str(self.root))
        for i in range(3):
            stem = f'{i:016x}_b'
            src = f'MSL {i}'.encode()
            (self.old / (stem + '.metal')).write_bytes(src)
            (ios / (stem + '.metallib')).write_bytes(b'TESTED ' + src if i < 2 else b'CUT FROM ANOTHER SOURCE')
            reflection = cache.with_compiler('ios', {'stage': 'vs'})
            if i == 2: reflection['chain_metal_cut'] = True
            (ios / (stem + '.json')).write_text(json.dumps(reflection))
        (ios / f'{2:016x}_bp.metallib').write_bytes(b'PULLING')
        self.assertTrue(shader_lib.pack(ios, leave_out=True))
        self.assertTrue(shader_lib.left_out_pulling(ios))

        notes = cache.fill(str(self.old), str(ios))
        self.assertEqual(cache.stats['ios', 'filled'], 2, notes)
        result = self.root / 'result.metallib'
        cache.compile('ios', str(self.old / f'{2:016x}_b.metal'), str(result))
        self.assertEqual(result.read_bytes(), b'TESTED MSL 2')

    def test_compile_split_keeps_every_piece(self):
        msl = self.root / 'unit.metal'; msl.write_bytes(b'UNIT'); a, b = self.root / 'a.metallib', self.root / 'b.metallib'
        split = lambda lib: (lib[:6], lib[6:])
        self.cache.compile_split('mac', str(msl), [str(a), str(b)], split)
        self.assertEqual((a.read_bytes(), b.read_bytes()), (b'TESTED', b' UNIT'))
        self.assertEqual(self.cache.stats['mac', 'compiled'], 1)
        a.unlink(); b.unlink()
        self.cache.compile_split('mac', str(msl), [str(a), str(b)], lambda lib: self.fail('a second compile'))
        self.assertEqual((a.read_bytes(), b.read_bytes()), (b'TESTED', b' UNIT'))
        self.assertEqual(self.cache.stats['mac', 'reused'], 1)
        c = self.root / 'c.metallib'; msl.write_bytes(b'FOLDED UNIT')   # three pieces: base, side and readable-tile libraries
        self.cache.compile_split('mac', str(msl), [str(a), str(b), str(c)], lambda lib: (lib[:6], lib[6:13], lib[13:]))
        a.unlink(); b.unlink(); c.unlink()
        self.cache.compile_split('mac', str(msl), [str(a), str(b), str(c)], lambda lib: self.fail('a second compile'))
        self.assertEqual((a.read_bytes(), b.read_bytes(), c.read_bytes()), (b'TESTED', b' FOLDED', b' UNIT'))

    def test_compile_split_failure_leaves_nothing(self):
        msl = self.root / 'unit.metal'; msl.write_bytes(b'UNIT'); a, b = self.root / 'a.metallib', self.root / 'b.metallib'
        def refuse(lib): raise ValueError('not a library')
        with self.assertRaises(ValueError): self.cache.compile_split('mac', str(msl), [str(a), str(b)], refuse)
        with self.assertRaises(ValueError): self.cache.compile_split('mac', str(msl), [str(a), str(b)], lambda lib: (lib,))   # fewer pieces than libraries
        self.assertEqual(sorted(p.name for p in self.root.glob('a.metallib*')), [])
        self.assertFalse(b.exists()); self.assertEqual(self.cache.stats['mac', 'compiled'], 0)


class BuildProgress(unittest.TestCase):
    """dmsh_build.py's DMSH_PROGRESS as ShaderWatch reads it (upstream NXNative d2939c1eb): the throttle within a step, the final count, the mesh libraries, one or two library images
    and the tables, the file gone at the end"""
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(); self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())

    def load_progress(self, path):   # dmsh_build.py's _prog and progress, run on their own
        start = next(i for i, n in enumerate(self.tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == '_prog' for t in n.targets))
        end = next(i for i, n in enumerate(self.tree.body) if i > start and isinstance(n, ast.FunctionDef) and n.name == 'progress') + 1
        ns: dict[str, Any] = dict(os=os, json=json, time=time, threading=threading, PROGRESS=str(path))
        exec(compile(ast.Module(body=self.tree.body[start:end], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        return ns

    def recorded(self, ns, path):   # every progress call, as ShaderWatch reads the file right after it
        watch, seen, orig = nsp.ShaderWatch(path), [], ns['progress']
        def record(*a, **kw):
            orig(*a, **kw); w = watch()
            if w is not None: seen.append(w)
        ns['progress'] = record
        return seen

    def test_throttle_within_a_step_and_at_once_on_a_new_step_or_a_final_count(self):
        prog = self.root / 'progress.json'; ns = self.load_progress(prog); now = [100.0]
        ns['time'] = types.SimpleNamespace(time=lambda: now[0])
        ns['progress']('compiling', 1, 10, cached=10, misses=0); self.assertEqual(json.loads(prog.read_text())['done'], 1)
        now[0] = 100.1
        ns['progress']('compiling', 2, 10, cached=10, misses=0); self.assertEqual(json.loads(prog.read_text())['done'], 1)   # within half a second of the same step
        ns['progress']('compiling', 10, 10, force=True, cached=10, misses=0); self.assertEqual(json.loads(prog.read_text())['done'], 10)   # the final count
        ns['progress']('c1 guard'); self.assertEqual(json.loads(prog.read_text()), {'step': 'c1 guard'})   # a new step

    def test_the_last_shader_and_the_mesh_libraries(self):
        prog = self.root / 'progress.json'; ns = self.load_progress(prog); seen = self.recorded(ns, prog)
        fn: ast.stmt = next(n for n in self.tree.body if isinstance(n, ast.FunctionDef) and n.name == 'finished')
        ns.update(DONE=collections.Counter(), keys=['a', 'b'], cache_hits={'a', 'b'}, NMISS=0)
        exec(compile(ast.Module(body=[fn], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        ns['finished'](); ns['finished']()
        self.assertEqual(seen[-1], {'step': 'compiling', 'done': 2, 'total': 2, 'unit': 'shaders', 'note': ''})
        seen.clear()
        start = next(i for i, n in enumerate(self.tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == '_mesh' for t in n.targets))
        end = next(i for i, n in enumerate(self.tree.body) if i > start and isinstance(n, ast.If)) + 1
        ns.update(cf=cf, NJ=2, GAME=None, mesh_finish=lambda pair: None, dmsh_chain=types.SimpleNamespace(mesh_pairs=lambda *a: {('v1', 'g1'), ('v2', 'g2')}))
        exec(compile(ast.Module(body=self.tree.body[start:end], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        self.assertEqual((seen[0], seen[-1]), ({'step': 'compiling mesh libraries', 'done': 0, 'total': 2, 'unit': 'pairs'},
                                               {'step': 'compiling mesh libraries', 'done': 2, 'total': 2, 'unit': 'pairs'}))

    def tail(self, ios=False, want=()):   # dmsh_build.py from the library images to its end, with one or two library folders
        tag = f'{"ios" if ios else "mac"}-{len(want)}'
        prog = self.root / f'progress-{tag}.json'; ns = self.load_progress(prog); seen = self.recorded(ns, prog)
        mac = self.root / f'mac-{tag}' / 'b-0123456789ab'; mac.mkdir(parents=True); (mac / '0000000000000001_b.metal').write_bytes(b'msl' * 100)
        ios_dir = self.root / f'ios-{tag}' / 'b-0123456789ab'
        if ios: ios_dir.mkdir(parents=True); (ios_dir / '0000000000000001_b.metallib').write_bytes(b'lib' * 100)
        funcs: list[ast.stmt] = [n for n in self.tree.body if isinstance(n, ast.FunctionDef) and n.name in ('label_dir', 'stage_dir', 'publish_library', 'owned_output')]
        store = shader_cache.Store(self.root / f'cas-{tag}.db'); self.addCleanup(store.close)
        ns.update(os=os, sys=sys, re=re, shutil=shutil, shader_lib=shader_lib, dmsh_chain=dmsh_chain, STORE=store, STAGE='stage/test', STAGE_DIR={}, OLD_IMAGE={},
                  OUT_KEY=re.compile(r'([0-9a-f]{16})_b'), out=str(mac), IOSOUT=str(ios_dir) if ios else None, want=set(want),
                  GAME=types.SimpleNamespace(id='0100000000000000', table=lambda n: self.root / n), INPUTS='aaaaaaaaaaaa', STAMP_BEFORE='aaaaaaaaaaaa',
                  __file__=str(TOOLS / 'dmsh_build.py'), subprocess=types.SimpleNamespace(run=lambda cmd, **kw: subprocess.CompletedProcess(cmd, 0, 'ok\n', '')))
        exec(compile(ast.Module(body=funcs, type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        start = next(i for i, n in enumerate(self.tree.body) if isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id == '_img_labels' for t in n.targets))
        with contextlib.redirect_stdout(io.StringIO()):
            exec(compile(ast.Module(body=self.tree.body[start:], type_ignores=[]), str(TOOLS / 'dmsh_build.py'), 'exec'), ns)
        return [s['step'] for s in seen], seen, prog.exists()

    def test_the_steps_after_the_shaders(self):
        steps, seen, left = self.tail()
        self.assertFalse(left)
        self.assertEqual(list(dict.fromkeys(steps)), ['writing the library image', 'c1 guard', 'uniform read extents'])
        img = [s for s in seen if s['step'] == 'writing the library image']
        self.assertEqual((img[0]['done'], img[-1]['done'], img[-1]['total'], img[-1]['unit']), (0, 2, 2, 'files'))
        self.assertIn('note', img[-1])
        steps, _, left = self.tail(ios=True)
        self.assertFalse(left)
        self.assertEqual(list(dict.fromkeys(steps)), ['writing the Mac library image', 'writing the iOS library image', 'c1 guard', 'uniform read extents'])
        steps, _, left = self.tail(want=('0000000000000001',))   # a partial build: no tables
        self.assertFalse(left)
        self.assertEqual(list(dict.fromkeys(steps)), ['writing the library image'])


class ShaderStageFullHits(unittest.TestCase):
    def _seed_pkg(self, root: Path, key: str):
        dm_dir = root / 'pkg'
        dm_dir.mkdir(exist_ok=True)
        rec = b'BTCDBTCD' + bytes.fromhex(key) + f'body-{key}'.encode()
        (dm_dir / 'ps_0.bin').write_bytes(rec)
        return dm_dir, rec

    def _digest(self, rec: bytes, tool_fp: str, code_fp: str, prof: bytes):
        return hashlib.sha256(
            b'record\0' + rec + b'\0map\0missing\0pc\0missing\0tools\0' + tool_fp.encode()
            + b'\0code\0' + code_fp.encode() + b'\0rule\0\0profile\0' + prof
            + b'\0pairs\0\0dual\0' + b'0'
        ).hexdigest()

    def test_full_hit_packs_directly_without_stage_entries_and_rewrites_chain(self):
        import shader_stage  # noqa: E402
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            k = '00000000000000aa'
            dm_dir, rec = self._seed_pkg(root, k)
            tool_fp, code_fp, side_fp, prof = 't1', 'c1', 's1', b'p1'
            d = self._digest(rec, tool_fp, code_fp, prof)
            fd = hashlib.sha256(f'{d}\x00{side_fp}\x000'.encode()).hexdigest()

            cache_dir = root / 'cache'
            cache_dir.mkdir()
            old_chain, new_chain = '111111111111', '222222222222'
            s_old = shader_cache.Store(cache_dir / f'cas-{old_chain}.db')
            meta = {
                'targets': ['ios', 'mac'],
                'files': {
                    'mac': [f'{k}_b.json', f'{k}_b.metal', f'{k}_b.metallib'],
                    'ios': [f'{k}_b.json', f'{k}_b.metallib', f'{k}_bp.metallib'],
                },
                'refl': {'dm_ctl': k, 'stage': 'ps', 'drv_reads': '', 'drv_unfillable': [], 'bindings': [], 'notes': []},
                'stats': {'SIDE_STATS': {'generated': 1}, 'MTL_REUSED': {'ios': 1}},
                'logs': [],
            }
            s_old.put(f'full/{fd}/meta.json', json.dumps(meta).encode())
            s_old.put(f'full/{fd}/mac/{k}_b.json', json.dumps({'key': f'{k}_b', 'chain': old_chain, 'stage': 'ps'}).encode())
            s_old.put(f'full/{fd}/mac/{k}_b.metal', b'fragment float4 main0() { return float4(1); }\n')
            s_old.put(f'full/{fd}/mac/{k}_b.metallib', b'MACLIB')
            s_old.put(f'full/{fd}/ios/{k}_b.json', json.dumps({'key': f'{k}_b', 'chain': old_chain, 'stage': 'ps'}).encode())
            s_old.put(f'full/{fd}/ios/{k}_b.metallib', b'IOSLIB')
            s_old.put(f'full/{fd}/ios/{k}_bp.metallib', b'IOSPULL')
            s_old.close()

            store = shader_cache.for_chain(cache_dir, new_chain, prefixes=('metallib/', 'shader/', 'full/', 'index/'), defer_adopts=True)
            self.addCleanup(store.close)
            cas_dbs = [store.path, *store.local_older_paths]

            res = shader_stage.check_caches(
                store=store, dm_dir=str(dm_dir), keys=[k], loc={k: ('ps_0.bin', 0)}, pairs={},
                facts={}, map_rows={}, map_conflict_rows={}, rule_sources={'ps_0.bin': b''},
                dual_want=set(), bf_want=set(), tool_fp=tool_fp.encode(), code_fp=code_fp,
                side_fp=side_fp, profile_rows=prof, labels=['mac', 'ios'], targets={'ios'},
                work_dir=str(root), progress_cb=lambda *a, **kw: None,
            )
            self.assertIn(k, res['full_hits'])
            self.assertEqual(res['hits'], [])

            counters = {
                'PRE_STATS': collections.Counter(), 'VIN_STATS': collections.Counter(),
                'PULL_STATS': collections.Counter(), 'SIDE_STATS': collections.Counter(),
                'BF_STATS': collections.Counter(), 'MTL': collections.Counter(),
            }
            full_sources, res_by_key, _ = shader_stage.replay_full_hits(
                cas_dbs, res['full_hits'], res['full_digests'], ['mac', 'ios'], {'ios'}, counters, lambda *a, **kw: None
            )
            self.assertEqual(res_by_key[k][1], 'ok')
            self.assertEqual(counters['SIDE_STATS']['generated'], 1)
            self.assertEqual(counters['MTL'][('ios', 'reused')], 1)

            adopted = shader_stage.retain_cross_gen_hits(store, cas_dbs, res['full_hits'], set(), res['digests'], res['full_digests'])
            self.assertGreater(adopted, 0)
            self.assertEqual(store.names('stage/'), set())

            mac_out = cache_dir / f'b-{new_chain}'
            ios_out = root / 'ios' / f'b-{new_chain}'
            mac_out.mkdir(parents=True); ios_out.mkdir(parents=True)
            for lbl, out_d in (('mac', mac_out), ('ios', ios_out)):
                shader_stage.pack_library(
                    label=lbl, d=str(out_d), sd=str(out_d), image=shader_lib.image_of(str(out_d)),
                    store=store, cas_dbs=[store.path], chain=new_chain, want=set(), old_image=None,
                    stamp_before=None, inputs='inp', stage_prefix='stage/test/',
                    direct_sources=full_sources.get(lbl, {}), on_progress=None, work_dir=str(root),
                    shader_lib_mod=shader_lib, romfs_mod=romfs, out_key_re=re.compile(r'([0-9a-f]{16})_b'),
                )
            # iOS image has rewritten chain and pulling library; Mac analysis image omits mac metallib
            ios_view = shader_lib.view(ios_out)
            self.assertEqual(json.loads((ios_view / f'{k}_b.json').read_text())['chain'], new_chain)
            self.assertEqual((ios_view / f'{k}_bp.metallib').read_bytes(), b'IOSPULL')
            mac_view = shader_lib.view(mac_out)
            self.assertEqual(json.loads((mac_view / f'{k}_b.json').read_text())['chain'], new_chain)
            self.assertFalse((mac_view / f'{k}_b.metallib').is_file())
            self.assertEqual(store.names('stage/'), set())

    def test_full_hit_target_expansion_misses_without_mac_libraries(self):
        import shader_stage  # noqa: E402
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            k = '00000000000000bb'
            dm_dir, rec = self._seed_pkg(root, k)
            tool_fp, code_fp, side_fp, prof = 't1', 'c1', 's1', b'p1'
            d = self._digest(rec, tool_fp, code_fp, prof)
            fd = hashlib.sha256(f'{d}\x00{side_fp}\x000'.encode()).hexdigest()

            cache_dir = root / 'cache'
            cache_dir.mkdir()
            s_old = shader_cache.Store(cache_dir / 'cas-111111111111.db')
            meta = {
                'targets': ['ios'],
                'files': {'mac': [f'{k}_b.json', f'{k}_b.metal'], 'ios': [f'{k}_b.json', f'{k}_b.metallib']},
                'refl': {'dm_ctl': k, 'stage': 'ps'}, 'stats': {}, 'logs': [],
            }
            s_old.put(f'full/{fd}/meta.json', json.dumps(meta).encode())
            for lbl, fns in meta['files'].items():
                for fn in fns:
                    s_old.put(f'full/{fd}/{lbl}/{fn}', b'X')
                    s_old.put(f'shader/{d}/{lbl}/{fn}', b'X')
            s_old.close()

            store = shader_cache.for_chain(cache_dir, '222222222222', prefixes=('metallib/', 'shader/', 'full/', 'index/'), defer_adopts=True)
            self.addCleanup(store.close)
            res = shader_stage.check_caches(
                store=store, dm_dir=str(dm_dir), keys=[k], loc={k: ('ps_0.bin', 0)}, pairs={},
                facts={}, map_rows={}, map_conflict_rows={}, rule_sources={'ps_0.bin': b''},
                dual_want=set(), bf_want=set(), tool_fp=tool_fp.encode(), code_fp=code_fp,
                side_fp=side_fp, profile_rows=prof, labels=['mac', 'ios'], targets={'mac', 'ios'},
                work_dir=str(root), progress_cb=lambda *a, **kw: None,
            )
            self.assertNotIn(k, res['full_hits'])
            self.assertNotIn(k, res['hits'])

    def test_thread_local_counter_isolates_concurrent_threads(self):
        tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
        cls = next((n for n in tree.body if isinstance(n, ast.ClassDef) and n.name == '_ThreadLocalCounter'), None)
        self.assertIsNotNone(cls, '_ThreadLocalCounter must exist in dmsh_build.py for DMSH_PROCS=0 stats isolation')
        assert cls is not None
        ns: dict[str, Any] = {'collections': collections, 'threading': threading}
        exec(compile(ast.Module(body=[cls], type_ignores=[]), '<tlcounter>', 'exec'), ns)
        ctr = ns['_ThreadLocalCounter']()
        deltas: list[dict] = []
        barrier = threading.Barrier(8)
        def worker(idx):
            ctr.begin_local()
            barrier.wait()
            for _ in range(idx + 1):
                ctr['generated'] += 1
            deltas.append(ctr.end_local())
        threads = [threading.Thread(target=worker, args=(i,)) for i in range(8)]
        for t in threads: t.start()
        for t in threads: t.join()
        self.assertEqual(sorted(d['generated'] for d in deltas), list(range(1, 9)))
        self.assertEqual(ctr['generated'], sum(range(1, 9)))

    def test_retain_cross_gen_hits_reports_adopted_dbs_only_on_success(self):
        import shader_stage  # noqa: E402
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            old_db = root / 'cas-111111111111.db'
            s_old = shader_cache.Store(old_db)
            s_old.put('full/fd1/mac/k_b.metal', b'M')
            s_old.close()
            cur = shader_cache.Store(root / 'cas-222222222222.db'); self.addCleanup(cur.close)
            cas_dbs = [cur.path, str(old_db)]
            adopted_dbs: set[str] = set()
            with mock.patch.object(cur, 'adopt_prefixes', return_value=0):
                shader_stage.retain_cross_gen_hits(
                    cur, cas_dbs, {'k': {'db': 1, 'files': {'mac': ['k_b.metal']}}},
                    set(), {'k': 'd1'}, {'k': 'fd1'}, adopted_dbs_out=adopted_dbs,
                )
            self.assertEqual(adopted_dbs, set())

    def test_output_fallback_does_not_leak_unvalidated_older_full_entry(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cache_dir = root / 'cache'; cache_dir.mkdir()
            k = '00000000000000cc'
            fd = 'a' * 64
            s_old = shader_cache.Store(cache_dir / 'cas-111111111111.db')
            s_old.put(f'full/{fd}/mac/{k}_b.metal', b'STALE-OLDER-METAL')
            s_old.close()
            store = shader_cache.for_chain(cache_dir, '222222222222', prefixes=('metallib/', 'shader/', 'full/', 'index/'), defer_adopts=True)
            self.addCleanup(store.close)
            tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
            fns: list[ast.stmt] = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name in ('label_dir', 'stage_dir', 'output')]
            ns: dict[str, Any] = dict(
                os=os, re=re, STORE=store, STAGE='stage/test', STAGE_DIR={}, out=str(root / 'out'), IOSOUT=None,
                want=set(), OLD_IMAGE={}, OUT_KEY=re.compile(r'([0-9a-f]{16})_b'), CHAIN='222222222222',
                full_digests={k: fd},
            )
            exec(compile(ast.Module(body=fns, type_ignores=[]), '<output>', 'exec'), ns)
            # Must NOT leak unvalidated entry from cas-old.db
            self.assertIsNone(ns['output']('mac', f'{k}_b.metal'))
            # Once written into current local DB (Phase-1 worker output), output() finds it
            store.put(f'full/{fd}/mac/{k}_b.metal', b'FRESH-LOCAL-METAL')
            self.assertEqual(ns['output']('mac', f'{k}_b.metal'), b'FRESH-LOCAL-METAL')

    def test_job_for_and_tf_layout_logs_captured_and_backfill_guarded(self):
        src = (TOOLS / 'dmsh_build.py').read_text()
        tree = ast.parse(src)
        # 1) _record_job_log exists, is called by job_for and tf_layout, and buffers pre-fin logs into _JOB_LOGS
        fn_names = {n.name for n in tree.body if isinstance(n, ast.FunctionDef)}
        self.assertIn('_record_job_log', fn_names)
        for target_fn in ('job_for', 'tf_layout'):
            node = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == target_fn)
            calls = {c.func.id for c in ast.walk(node) if isinstance(c, ast.Call) and isinstance(c.func, ast.Name)}
            self.assertIn('_record_job_log', calls, f'{target_fn} should route [RED] logs through _record_job_log')
            self.assertNotIn('print', calls, f'{target_fn} should not bypass _record_job_log with bare print()')
        # Exercise _record_job_log both before fin() (buffers in _JOB_LOGS) and inside fin() (appends to _SHADER_LOG.lines)
        ns: dict[str, Any] = {'threading': threading, 'struct': struct}
        defs: list[ast.stmt] = [
            n for n in tree.body
            if (isinstance(n, ast.Assign) and any(isinstance(t, ast.Name) and t.id in ('_SHADER_LOG', '_JOB_LOGS', '_JOB_LOGS_LOCK') for t in n.targets))
            or (isinstance(n, ast.AnnAssign) and isinstance(n.target, ast.Name) and n.target.id in ('_JOB_LOGS',))
            or (isinstance(n, ast.FunctionDef) and n.name in ('_record_job_log', '_pop_job_logs', 'tf_layout'))
        ]
        exec(compile(ast.Module(body=defs, type_ignores=[]), '<job_logs>', 'exec'), ns)
        bad_ctl = bytearray(0x700)
        struct.pack_into('<4H', bad_ctl, 0x6dc, 16, 0, 0, 0)
        bad_ctl[0x6e8] = 1
        bad_ctl[0xdc] = 0x10   # invalid output location (< 0x20) triggers [RED] log
        bad_ctl[0x4dc] = 4
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(ns['tf_layout']('00000000000000dd', bytes(bad_ctl)))
        popped = ns['_pop_job_logs']('00000000000000dd')
        self.assertEqual(len(popped), 1)
        self.assertIn('[RED] 00000000000000dd: transform feedback buffer 0', popped[0])
        self.assertEqual(ns['_pop_job_logs']('00000000000000dd'), ())
        # Inside fin() (_SHADER_LOG.lines active), _record_job_log appends directly without touching _JOB_LOGS
        ns['_SHADER_LOG'].lines = []
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(ns['tf_layout']('00000000000000ee', bytes(bad_ctl)))
        self.assertEqual(len(ns['_SHADER_LOG'].lines), 1)
        self.assertEqual(ns['_pop_job_logs']('00000000000000ee'), ())
        # 2) backfill_shared_mtl is guarded so 100% same-gen full-hit rebuilds skip scanning
        self.assertIn("len(FULL_HITS) < len(keys) or getattr(STORE, 'local_older_paths', ())", src)


if __name__ == '__main__':
    unittest.main()
