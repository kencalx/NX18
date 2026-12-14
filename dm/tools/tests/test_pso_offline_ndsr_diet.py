"""Offline .mtl4a pipeline archive NDSR compute diet (dm/gfx/tools/pso_offline.py):
NDSR 1-tex-1-img-push compute upscale shaders intercepted 100% by native MetalFX are omitted from
offline pipeline archives by default, while multi-texture NDSR helper pre-pass shaders and non-NDSR
compute shaders stay in the archive, and --keep-upscaler-compute retains every NDSR compute shader.
No game files, Xcode or GPU needed."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
spec = importlib.util.spec_from_file_location('pso_offline', REPO / 'dm/gfx/tools/pso_offline.py')
assert spec and spec.loader, 'cannot load dm/gfx/tools/pso_offline.py'
po = importlib.util.module_from_spec(spec)
spec.loader.exec_module(po)
CHAIN = '0123456789ab'


def tag(name, data):
    return name + struct.pack('<H', len(data)) + data


def metallib(funcs):
    """Minimal .metallib header readable by pso_offline.constants()."""
    fc_idx = {'dm_border_off': 216, 'dm_pool_mark_off': 218, 'dm_gmem_log_off': 219}
    fl = struct.pack('<I', len(funcs))
    for name, _ in funcs:
        body = tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0') + b'ENDT'
        fl += struct.pack('<I', 4 + len(body)) + body
    pm = b''
    for _, const in funcs:
        names = const if isinstance(const, tuple) else ()
        cnst = struct.pack('<H', len(names)) + b''.join(
            n.encode() + b'\0\x35' + struct.pack('<H', fc_idx.get(n, 0xffff)) + b'\0'
            for n in names
        )
        body = (tag(b'CNST', cnst) if names else b'') + b'ENDT'
        pm += struct.pack('<I', len(body)) + body
    fo = 0x58
    po_ = fo + len(fl)
    head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, len(fl), po_, len(pm))
    head += b'\0' * (fo - len(head))
    return head + fl + pm + b'BC\xc0\xde'


def cuttable_metallib(funcs):
    """Minimal .metallib with OFFT/MDSZ + AIR payloads that dmsh_side.cut() can prune."""
    fc_idx = {'dm_border_off': 216, 'dm_pool_mark_off': 218, 'dm_gmem_log_off': 219}
    pms, prs, bcs = [], [], []
    for name, const in funcs:
        names = const if isinstance(const, tuple) else ()
        cnst = struct.pack('<H', len(names)) + b''.join(
            n.encode() + b'\0\x35' + struct.pack('<H', fc_idx.get(n, 0xffff)) + b'\0'
            for n in names
        )
        pms.append((tag(b'CNST', cnst) if names else b'') + b'ENDT')
        prs.append(b'ENDT')
        bcs.append(f'BC\xc0\xde<{name}>'.encode('latin1'))
    fl = struct.pack('<I', len(funcs))
    pm_off = pr_off = bc_off = 0
    for (name, _), pm, pr, bc in zip(funcs, pms, prs, bcs):
        body = (
            tag(b'NAME', name.encode() + b'\0')
            + tag(b'TYPE', b'\0')
            + tag(b'OFFT', struct.pack('<QQQ', pm_off, pr_off, bc_off))
            + tag(b'MDSZ', struct.pack('<Q', len(bc)))
            + b'ENDT'
        )
        fl += struct.pack('<I', 4 + len(body)) + body
        pm_off += 4 + len(pm)
        pr_off += 4 + len(pr)
        bc_off += len(bc)
    pm_sec = b''.join(struct.pack('<I', len(x)) + x for x in pms)
    pr_sec = b''.join(struct.pack('<I', len(x)) + x for x in prs)
    bc_sec = b''.join(bcs)
    fo = 0x58
    po_ = fo + len(fl)
    pro = po_ + len(pm_sec)
    bo = pro + len(pr_sec)
    head = (
        b'MTLB'
        + b'\0' * 12
        + struct.pack('<Q', bo + len(bc_sec))
        + struct.pack('<QQQQQQQQ', fo, len(fl), po_, len(pm_sec), pro, len(pr_sec), bo, len(bc_sec))
    )
    return head + fl + pm_sec + pr_sec + bc_sec


def ndsr_upscale_bindings(img_type='texture2d<float, access::write>'):
    """Realistic <key>_b.json bindings for a 1-tex-1-img-push NDSR compute upscale shader."""
    return [
        {'kind': 'drvcb', 'bank': 24, 'arg_id': 0, 'msl_name': 'cp_c24', 'msl_type': 'constant uint4*'},
        {'kind': 'c1', 'arg_id': 1, 'msl_name': 'cp_c1', 'msl_type': 'constant uint4*'},
        {'kind': 'tex', 'reg': 0, 'arg_id': 2, 'msl_name': 'cp_t_cb2_8', 'msl_type': 'texture2d<float>'},
        {'kind': 'samp_tex', 'reg': 0, 'arg_id': 3, 'msl_name': 'cp_t_cb2_8Smplr', 'msl_type': 'sampler'},
        {'kind': 'img', 'reg': 0, 'arg_id': 4, 'msl_name': 'cp_i_cb2_48', 'msl_type': img_type},
    ]


def ndsr_helper_multi_tex_bindings():
    """Multi-texture helper pre-pass inside an NDSR pack (e.g. Ocarina of Time VR pre-pass)."""
    return [
        {'kind': 'drvcb', 'bank': 24, 'arg_id': 0, 'msl_name': 'cp_c24', 'msl_type': 'constant uint4*'},
        {'kind': 'tex', 'reg': 0, 'arg_id': 1, 'msl_name': 'cp_t_cb2_8', 'msl_type': 'texture2d<float>'},
        {'kind': 'tex', 'reg': 1, 'arg_id': 2, 'msl_name': 'cp_t_cb2_A', 'msl_type': 'texture2d<float>'},
        {'kind': 'img', 'reg': 0, 'arg_id': 3, 'msl_name': 'cp_i_cb2_48', 'msl_type': 'texture2d<float, access::write>'},
    ]


class NdsrHelpers(unittest.TestCase):
    def test_upscaler_compute_keys_matches_game_py_rule(self):
        with tempfile.TemporaryDirectory() as td:
            m = Path(td) / 'shader_map.tsv'
            m.write_text(
                'package\tindex\tstage\tdm_ctl_sha16\tsource\n'
                'vs_other.bin\t0\tvertex\t1111111111111111\t/Lib/agl/agl_ndsr.pck#NDSR@0x100\n'
                'cs_other.bin\t1\tcompute\t7629d857a0a93833\t/Lib/agl/agl_ndsr.pck#NDSR@0xeb300\n'
                'cs_other.bin\t2\tcompute\tfa3033d05c0a41d6\t/Lib/agl/agl_ndsr_vr_light.pck#NDSR@0x12a0\n'
                'cs_other.bin\t3\tcompute\tbe9b5cdef1a9d753\t/Data/resources.assets#BoundsReduction#Reduce.0\n'
                'cs_other.bin\t4\tcompute\t2222222222222222\t/movie/ndve.bin#NDVE@0x200\n'
                'cs_other.bin\t5\tcompute\t3333333333333333\t/Shaders/post.bnsh#0\n',
                encoding='utf-8',
            )
            keys = po.upscaler_compute_keys([m, Path(td) / 'missing.tsv'])
            self.assertEqual(keys, {'7629d857a0a93833', 'fa3033d05c0a41d6'})
            self.assertEqual(po.upscaler_compute_keys([]), set())
            self.assertEqual(po.upscaler_compute_keys(None), set())

    def test_is_ndsr_upscale_reflection_exact_shape(self):
        self.assertTrue(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': ndsr_upscale_bindings()}))
        self.assertTrue(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': ndsr_upscale_bindings('texture2d<half, access::read_write>')}))
        # Stage defaults to 'cs' when omitted
        self.assertTrue(po.is_ndsr_upscale_reflection({'bindings': ndsr_upscale_bindings()}))
        # Non-compute stages rejected
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'ps', 'bindings': ndsr_upscale_bindings()}))
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'vs', 'bindings': ndsr_upscale_bindings()}))
        # Missing or empty bindings rejected
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs'}))
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': []}))
        # Multi-texture helper pre-pass rejected
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': ndsr_helper_multi_tex_bindings()}))
        # Read-only image rejected
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': ndsr_upscale_bindings('texture2d<float, access::read>')}))
        # Extra writable image rejected
        two_imgs = ndsr_upscale_bindings() + [{'kind': 'img', 'reg': 1, 'msl_type': 'texture2d<float, access::write>'}]
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': two_imgs}))
        # Missing push constants (only bank 0) rejected
        no_push = [b for b in ndsr_upscale_bindings() if not (b['kind'] == 'drvcb' and b.get('bank') == 24)]
        no_push.append({'kind': 'drvcb', 'bank': 0, 'arg_id': 0, 'msl_name': 'cp_c0', 'msl_type': 'constant uint4*'})
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': no_push}))
        # Any SSBO or raw global memory rejected
        for sbuf_kind in ('sbuf', 'sbuf_ubo', 'sbuf_push', 'gmem_map', 'gmem_log'):
            with_ssbo = ndsr_upscale_bindings() + [{'kind': sbuf_kind, 'reg': 0, 'rw': True}]
            self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': with_ssbo}), sbuf_kind)
        # Bindless / extra texture binding rejected
        with_tbuf = ndsr_upscale_bindings() + [{'kind': 'tbuf', 'reg': 1}]
        self.assertFalse(po.is_ndsr_upscale_reflection({'stage': 'cs', 'bindings': with_tbuf}))


class PlanComputeDiet(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.lib = self.tmp / f'b-{CHAIN}'
        self.lib.mkdir()

    def write_cs(self, key, bindings=None, funcs=(('main0', False),)):
        refl = {'chain': CHAIN, 'stage': 'cs', 'entry': 'main0'}
        if bindings is not None:
            refl['bindings'] = bindings
        (self.lib / f'{key}_b.json').write_text(json.dumps(refl), encoding='utf-8')
        (self.lib / f'{key}_b.metallib').write_bytes(metallib(funcs))

    def test_legacy_plan_compute_keeps_all_and_exact_left_keys(self):
        k_up = '7629d857a0a93833'
        self.write_cs(k_up, ndsr_upscale_bindings())
        pipes, left = po.plan_compute(self.lib, CHAIN, [f'{k_up}_b'])
        self.assertEqual(pipes, [(f'{k_up}_b', 'main0')])
        self.assertEqual(left, {'reflection': 0, 'library': 0, 'entry': 0, 'constants': 0})

    def test_skip_upscalers_omits_only_ndsr_upscale_compute(self):
        k_up = '7629d857a0a93833'       # NDSR 1-tex-1-img-push upscale -> skipped
        k_helper = '0123456789abcdef'   # NDSR multi-texture helper pre-pass -> kept
        k_plain = 'fedcba9876543210'    # non-NDSR compute shader (even with same bindings) -> kept
        self.write_cs(k_up, ndsr_upscale_bindings())
        self.write_cs(k_helper, ndsr_helper_multi_tex_bindings())
        self.write_cs(k_plain, ndsr_upscale_bindings())

        pipes, left = po.plan_compute(
            self.lib,
            CHAIN,
            [f'{k_up}_b', f'{k_helper}_b', f'{k_plain}_b', f'{k_up}_b'],
            skip_upscalers={k_up, k_helper},
        )
        self.assertEqual(pipes, [(f'{k_helper}_b', 'main0'), (f'{k_plain}_b', 'main0')])
        self.assertEqual(left, {'reflection': 0, 'library': 0, 'entry': 0, 'constants': 0, 'upscaler': 1})


class MainCliDiet(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.lib = self.tmp / f'b-{CHAIN}'
        self.lib.mkdir()
        self.prof = self.tmp / '0400000000001000'
        self.prof.mkdir()
        self.out = self.tmp / 'out'
        self.work = self.tmp / 'work'

        # Minimal render pair so main() builds a valid script
        for k in ('vs00000000000001', 'fs00000000000001'):
            (self.lib / f'{k}_b.json').write_text(json.dumps({'chain': CHAIN, 'entry': 'main0'}), encoding='utf-8')
            (self.lib / f'{k}_b.metallib').write_bytes(metallib([('main0', False)]))
        (self.prof / 'game.tsv').write_text('title_id\t0400000000001000\nname\tNDSR Test\n', encoding='utf-8')
        (self.prof / 'shader_pairs.tsv').write_text('vs00000000000001\tfs00000000000001\n', encoding='utf-8')

        self.k_up = '7629d857a0a93833'
        self.k_helper = '0123456789abcdef'
        self.k_regular = 'fedcba9876543210'

        for k, binds in (
            (self.k_up, ndsr_upscale_bindings()),
            (self.k_helper, ndsr_helper_multi_tex_bindings()),
            (self.k_regular, ndsr_upscale_bindings()),
        ):
            (self.lib / f'{k}_b.json').write_text(
                json.dumps({'chain': CHAIN, 'stage': 'cs', 'entry': 'main0', 'bindings': binds}),
                encoding='utf-8',
            )
            (self.lib / f'{k}_b.metallib').write_bytes(metallib([('main0', False)]))

        (self.prof / 'shader_map.tsv').write_text(
            'package\tindex\tstage\tdm_ctl_sha16\tsource\n'
            f'cs_other.bin\t0\tcompute\t{self.k_up}\t/Lib/agl/agl_ndsr.pck#NDSR@0xeb300\n'
            f'cs_other.bin\t1\tcompute\t{self.k_helper}\t/Lib/agl/agl_ndsr_vr.pck#NDSR@0x1000\n'
            f'cs_other.bin\t2\tcompute\t{self.k_regular}\t/Shaders/lighting.bnsh#0\n',
            encoding='utf-8',
        )

    def run_script_only(self, extra_args):
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = po.main([
                '--msl', str(self.lib),
                '--out', str(self.out),
                '--work', str(self.work),
                '--script-only',
                *extra_args,
            ])
        self.assertEqual(rc, 0)
        cfg = json.loads((self.work / 'bases.mtl4-json').read_text(encoding='utf-8'))
        cs_descs = [d['compute_function_descriptor'] for d in cfg['pipeline_descriptors'].get('compute_pipeline_descriptors', ())]
        return cs_descs, buf.getvalue()

    def test_default_skips_ndsr_upscaler_keeps_helper_and_non_ndsr(self):
        cs_descs, out = self.run_script_only([
            '--pairs', str(self.prof / 'shader_pairs.tsv'),
            '--shader-map', str(self.prof / 'shader_map.tsv'),
        ])
        self.assertEqual(cs_descs, [f'fnd:{self.k_helper}_b.main0', f'fnd:{self.k_regular}_b.main0'])
        self.assertIn('upscaler 1', out)
        self.assertIn('skipped 1 NDSR upscaler compute shader(s)', out)

    def test_keep_upscaler_compute_retains_all_ndsr_shaders(self):
        cs_descs, out = self.run_script_only([
            '--pairs', str(self.prof / 'shader_pairs.tsv'),
            '--shader-map', str(self.prof / 'shader_map.tsv'),
            '--keep-upscaler-compute',
        ])
        self.assertEqual(
            cs_descs,
            [f'fnd:{self.k_up}_b.main0', f'fnd:{self.k_helper}_b.main0', f'fnd:{self.k_regular}_b.main0'],
        )
        self.assertNotIn('skipped', out)

    def test_game_profile_path_skips_by_default_and_retains_with_flag(self):
        cs_descs, out = self.run_script_only(['--game', str(self.prof)])
        self.assertEqual(cs_descs, [f'fnd:{self.k_helper}_b.main0', f'fnd:{self.k_regular}_b.main0'])
        self.assertIn('skipped 1 NDSR upscaler compute shader(s)', out)

        cs_kept, out_kept = self.run_script_only(['--game', str(self.prof), '--keep-upscaler-compute'])
        self.assertEqual(
            cs_kept,
            [f'fnd:{self.k_up}_b.main0', f'fnd:{self.k_helper}_b.main0', f'fnd:{self.k_regular}_b.main0'],
        )
        self.assertNotIn('skipped', out_kept)


class GmemLogSpecializationAndBatching(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.lib = self.tmp / f'b-{CHAIN}'
        self.lib.mkdir()
        self.work = self.tmp / 'work'

    def write_shader(self, key, refl, libs):
        base = {'chain': CHAIN, 'entry': 'main0', **refl}
        (self.lib / f'{key}_b.json').write_text(json.dumps(base), encoding='utf-8')
        for suffix, funcs in libs.items():
            (self.lib / f'{key}{suffix}.metallib').write_bytes(metallib(funcs))

    def test_gmem_log_constant_and_twin_descriptors(self):
        self.assertEqual(po.GMEM_LOG_CONSTANT, 'dm_gmem_log_off')
        self.assertEqual(po.GMEM_LOG_VALUE, (219, True))
        self.assertIn('dm_gmem_log_off', po.KNOWN_CONSTANTS)
        self.assertNotIn('dm_gmem_log_off', po.HOST_CONSTANTS)

        # Render vertex (no stage inputs -> own _b), fragments with gmem_log_off alone, border+gmem_log, pool_mark+gmem_log, and negative control
        self.write_shader('vn', {'vertex_inputs': []}, {'_b': [('main0', ('dm_border_off',))]})
        self.write_shader('vp', {'pull': {'entry': 'main0'}, 'vertex_inputs': [{'location': 0}]},
                          {'_b': [('main0', False)], '_bp': [('main0', ('dm_border_off',))]})
        self.write_shader('fg', {}, {'_b': [('main0', ('dm_gmem_log_off',))]})
        self.write_shader('fbg', {}, {'_b': [('main0', ('dm_border_off', 'dm_gmem_log_off'))]})
        self.write_shader('fmg', {}, {'_b': [('main0', ('dm_border_off', 'dm_pool_mark_off', 'dm_gmem_log_off'))]})
        self.write_shader('fb', {}, {'_b': [('main0', ('dm_border_off',))]})
        self.write_shader('fx', {}, {'_b': [('main0', ('dm_gmem_log_off', 'unknown_const'))]})

        bases, rest, _ = po.plan(self.lib, CHAIN, [('vn', 'fg'), ('vn', 'fbg'), ('vn', 'fmg'), ('vn', 'fb'), ('vn', 'fx')], False)
        self.assertEqual(bases, [
            ('vn_b', 'main0', 'fg_b', 'main0'),
            ('vn_b', 'main0', 'fbg_b', 'main0'),
            ('vn_b', 'main0', 'fmg_b', 'main0'),
            ('vn_b', 'main0', 'fb_b', 'main0'),
        ])
        self.assertEqual(rest, [('vn', 'fx')])

        cfg = po.script(self.lib, bases)
        spec = {x['label']: [(c['id']['data'], c['value']['data']) for c in x['constant_values']]
                for x in cfg['function_descriptors']['specialized_function_descriptors']}
        self.assertEqual(spec['fg_b.main0.host'], [])
        self.assertEqual(spec['fg_b.main0.host_gl'], [(219, True)])
        self.assertEqual(spec['fbg_b.main0.host'], [(216, True)])
        self.assertEqual(spec['fbg_b.main0.host_gl'], [(216, True), (219, True)])
        self.assertEqual(spec['fmg_b.main0.host'], [(216, True)])
        self.assertEqual(spec['fmg_b.main0.host_pm'], [(216, True), (218, True)])
        self.assertEqual(spec['fmg_b.main0.host_gl'], [(216, True), (219, True)])
        self.assertEqual(spec['fmg_b.main0.host_pm_gl'], [(216, True), (218, True), (219, True)])
        self.assertNotIn('fb_b.main0.host_gl', spec)

        rp = [(x['vertex_function_descriptor'], x['fragment_function_descriptor'])
              for x in cfg['pipeline_descriptors']['render_pipeline_descriptors']]
        self.assertEqual(rp, [
            ('fnd:vn_b.main0.host', 'fnd:fg_b.main0.host'),
            ('fnd:vn_b.main0.host', 'fnd:fg_b.main0.host_gl'),
            ('fnd:vn_b.main0.host', 'fnd:fbg_b.main0.host'),
            ('fnd:vn_b.main0.host', 'fnd:fbg_b.main0.host_gl'),
            ('fnd:vn_b.main0.host', 'fnd:fmg_b.main0.host'),
            ('fnd:vn_b.main0.host', 'fnd:fmg_b.main0.host_pm'),
            ('fnd:vn_b.main0.host', 'fnd:fmg_b.main0.host_gl'),
            ('fnd:vn_b.main0.host', 'fnd:fmg_b.main0.host_pm_gl'),
            ('fnd:vn_b.main0.host', 'fnd:fb_b.main0.host'),
        ])
        self.assertEqual(po.mark_twins(cfg, bases, []), 2)
        self.assertEqual(po.gmem_log_twins(cfg), 4)

        # Pulling base keeps standard descriptor only
        pb, _, _ = po.plan(self.lib, CHAIN, [('vp', 'fg')], False)
        pcfg = po.script(self.lib, pb)
        self.assertEqual([x['fragment_function_descriptor'] for x in pcfg['pipeline_descriptors']['render_pipeline_descriptors']],
                         ['fnd:fg_b.main0.host'])

        # Compute shader with dm_gmem_log_off gets twin (.host and .host_gl); one without gets only .host
        self.write_shader('kg', {'stage': 'cs'}, {'_b': [('main0', ('dm_border_off', 'dm_gmem_log_off'))]})
        self.write_shader('kb', {'stage': 'cs'}, {'_b': [('main0', ('dm_border_off',))]})
        computes, cleft = po.plan_compute(self.lib, CHAIN, ['kg_b', 'kb_b'])
        self.assertEqual((computes, cleft['constants']), ([('kg_b', 'main0'), ('kb_b', 'main0')], 0))
        ccfg = po.script(self.lib, [], computes)
        self.assertEqual([x['compute_function_descriptor'] for x in ccfg['pipeline_descriptors']['compute_pipeline_descriptors']],
                         ['fnd:kg_b.main0.host', 'fnd:kg_b.main0.host_gl', 'fnd:kb_b.main0.host'])
        self.assertEqual(po.gmem_log_twins(ccfg), 1)

    def test_compile_batch_builds_and_writes_script_once_per_uncached_batch(self):
        (self.lib / 'v_bp.metallib').write_bytes(cuttable_metallib([('main0', False), ('main0_z', False)]))
        (self.lib / 'f_b.metallib').write_bytes(cuttable_metallib([('main0', False)]))
        bases = [('v_bp', 'main0_z', 'f_b', 'main0')]
        script_calls = []
        write_calls = []
        orig_script = po.script
        orig_write = po.write_script

        def count_script(*a, **kw):
            script_calls.append(a)
            return orig_script(*a, **kw)

        def count_write(*a, **kw):
            write_calls.append(a)
            return orig_write(*a, **kw)

        def fake_compile(js, part, work, arch, platform, osmin, count):
            cfg = json.loads(js.read_text(encoding='utf-8'))
            # Rebound paths: pruned multi-entry v_bp lives in work/libraries; unpruned f_b symlinks/copies from self.lib
            by_label = {lib['label']: Path(lib['path']).resolve() for lib in cfg['libraries']}
            self.assertEqual(by_label['v_bp'], (work / 'libraries' / 'v_bp.metallib').resolve())
            self.assertIn(by_label['f_b'], {(self.lib / 'f_b.metallib').resolve(), (work / 'libraries' / 'f_b.metallib').resolve()})
            part.write_bytes(b'archive')

        with mock.patch.object(po, 'script', count_script), \
             mock.patch.object(po, 'write_script', count_write), \
             mock.patch.object(po, 'compile_archive', fake_compile):
            dst, reused = po.compile_batch(self.lib, bases, self.work, 'applegpu_g19p', 'ios', '27.2', 'AIR-TT 1.0')
        self.assertFalse(reused)
        self.assertTrue(dst.is_file())
        self.assertEqual(len(script_calls), 1, 'script() must run once per uncached batch')
        self.assertEqual(len(write_calls), 1, 'write_script() must run once per uncached batch')

    def test_real_libraries_prunes_from_single_file_romfs_image(self):
        v_raw = cuttable_metallib([('main0', ('dm_border_off',)), ('main0_z', ('dm_border_off',)), ('main0_wl', False)])
        f_raw = cuttable_metallib([('main0', False), ('main0_early', False)])
        (self.lib / 'v_bp.metallib').write_bytes(v_raw)
        (self.lib / 'f_b.metallib').write_bytes(f_raw)
        self.assertTrue(po.shader_lib.pack(str(self.lib), say=lambda m: None))
        self.assertFalse(self.lib.exists())
        self.assertTrue(Path(po.shader_lib.image_of(str(self.lib))).is_file())

        bases = [('v_bp', 'main0', 'f_b', 'main0'), ('v_bp', 'main0_z', 'f_b', 'main0')]
        # Works both through shader_lib.view() (.img path) and through the logical folder path b-<chain>
        for lib_arg in (po.shader_lib.view(str(self.lib)), self.lib):
            real = po.real_libraries(lib_arg, bases, self.work)
            self.assertEqual(real, self.work / 'libraries')
            self.assertEqual(po.constants(real / 'v_bp.metallib'), {'main0': ('dm_border_off',)})
            self.assertEqual(po.constants(real / 'v_bp@main0_z.metallib'), {'main0_z': ('dm_border_off',)})
            self.assertEqual(po.functions(real / 'f_b.metallib'), {'main0': False})
            self.assertLess((real / 'f_b.metallib').stat().st_size, len(f_raw))
            po.clear_real_libraries(self.work)


if __name__ == '__main__':
    unittest.main()
