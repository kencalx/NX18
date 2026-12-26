"""Differential parity tests between native `nx18-fast` and the Python reference paths."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

REPO = Path(__file__).resolve().parents[3]
for sub in ('dm/tools', 'dm/gfx/tools', 'dm/ios/tools'):
    sys.path.insert(0, str(REPO / sub))

import c1_guard  # noqa: E402
import cb_extent  # noqa: E402
import dmsh_abi  # noqa: E402
import nx18_fast  # noqa: E402
import romfs  # noqa: E402
import shader_cache  # noqa: E402
import shader_lib  # noqa: E402


def _fast_run(args: list[str], **kw) -> subprocess.CompletedProcess[str]:
    r = nx18_fast.run(args, **kw)
    assert r is not None
    return r


def _fast_spec(subcmd: str, spec: dict, **kw) -> subprocess.CompletedProcess[str]:
    r = nx18_fast.run_json_spec(subcmd, spec, **kw)
    assert r is not None
    return r


class Nx18FastParityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not nx18_fast.available():
            raise unittest.SkipTest('nx18-fast binary not built')

    def test_source_sha_matches(self):
        r = _fast_run(['--source-sha'], capture=True)
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout.strip(), nx18_fast.source_sha())

    def test_shader_pack_and_subset_parity(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / 'b-0123456789ab'
            src.mkdir()
            # Create 48 synthetic metallibs (triggers dictionary training >= 32)
            shared_payload = (b'MTLB' + b'\x00\x01\x02\x03' * 256)
            for i in range(48):
                k = f'{i:016x}'
                (src / f'{k}_b.metallib').write_bytes(shared_payload + f'shader-{i}'.encode() * 16)
                (src / f'{k}_b.json').write_text(json.dumps({'key': f'{k}_b', 'c1': '00' * 16, 'bindings': []}))
                (src / f'{k}_b.metal').write_text(f'// shader {i}\n')
            (src / 'inputs.tsv').write_text('game\t0100000000000000\ninputs\tabcdef012345\n')
            (src / '_b_build.json').write_text('{}')

            spec_entries = {}
            for p in sorted(src.iterdir()):
                spec_entries[p.name] = {'file': str(p)}
            # Share one pair
            spec_entries['0000000000000001_b.metallib']['share'] = 'dup0'
            spec_entries['0000000000000000_b.metallib']['share'] = 'dup0'

            dst_img = root / 'b-0123456789ab.img'
            r = _fast_spec('shader-pack', {
                'dst': str(dst_img),
                'compress': True,
                'level': 3,
                'entries': spec_entries,
            })
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue(dst_img.is_file())
            self.assertEqual(dst_img.read_bytes()[:8], b'DMROMFS2')

            img = romfs.Image(str(dst_img))
            names = {n for n, _ in img.children(0)}
            self.assertEqual(names, set(spec_entries.keys()))
            for name in sorted(names):
                if name == '0000000000000001_b.metallib':
                    continue
                self.assertEqual((romfs.Path(str(dst_img)) / name).read_bytes(), (src / name).read_bytes(), name)

            # Subset parity (copy image alone so shader_lib.view reads the image, not the sibling folder)
            import shutil
            alone_img = root / 'alone.img'
            shutil.copy2(dst_img, alone_img)
            sub_rust = root / 'sub_rust.img'
            sub_py = root / 'sub_py.img'
            rr = _fast_run(['shader-subset', str(alone_img), str(sub_rust), '--skip-suffix', '_bp.metallib'], capture=True)
            self.assertEqual(rr.returncode, 0, rr.stderr)
            from unittest.mock import patch
            with patch.dict(os.environ, {'NX18_NO_RUST': '1'}):
                shader_lib.subset(str(alone_img), str(sub_py), ('_bp.metallib',))
            im_r = romfs.Image(str(sub_rust))
            im_p = romfs.Image(str(sub_py))
            self.assertEqual({n for n, _ in im_r.children(0)}, {n for n, _ in im_p.children(0)})
            for n, _ in im_r.children(0):
                self.assertEqual((romfs.Path(str(sub_rust)) / n).read_bytes(), (romfs.Path(str(sub_py)) / n).read_bytes())

    def test_shader_pack_from_cas_db(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            db_path = root / 'cas-0123456789ab.db'
            store = shader_cache.Store(str(db_path))
            payload_a = b'MTLB' + b'A' * 512
            payload_b = b'{"ok":true}\n'
            store.put('stage/x/mac/000000000000000a_b.metallib', payload_a)
            store.put('stage/x/mac/000000000000000a_b.json', payload_b)
            store.close()
            dst = root / 'out.img'
            r = _fast_spec('shader-pack', {
                'dst': str(dst),
                'compress': True,
                'level': 3,
                'cas_db': str(db_path),
                'entries': {
                    '000000000000000a_b.metallib': {'cas': 'stage/x/mac/000000000000000a_b.metallib'},
                    '000000000000000a_b.json': {'cas': 'stage/x/mac/000000000000000a_b.json'},
                },
            })
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual((romfs.Path(str(dst)) / '000000000000000a_b.metallib').read_bytes(), payload_a)
            self.assertEqual((romfs.Path(str(dst)) / '000000000000000a_b.json').read_bytes(), payload_b)

    def test_cache_check_multi_db_full_hits_base_hits_and_target_subsetting(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            dm_dir = root / 'pkg'
            dm_dir.mkdir()
            ka, kb, kc, kd = '000000000000000a', '000000000000000b', '000000000000000c', '000000000000000d'
            recs = {}
            pkg_bytes = bytearray()
            for k in (ka, kb, kc, kd):
                rec = b'BTCDBTCD' + bytes.fromhex(k) + f'body-{k}'.encode()
                recs[k] = rec
                pkg_bytes.extend(rec)
            (dm_dir / 'ps_0.bin').write_bytes(bytes(pkg_bytes))

            tool_fp, code_fp, side_fp, prof = 'tool1', 'code1', 'side1', 'prof1'

            def sha_digest(k: str) -> str:
                h = hashlib.sha256()
                h.update(b'record\0' + recs[k] + b'\0map\0missing\0pc\0missing\0tools\0' + tool_fp.encode()
                         + b'\0code\0' + code_fp.encode() + b'\0rule\0\0profile\0' + prof.encode()
                         + b'\0pairs\0\0dual\0' + b'0')
                return h.hexdigest()

            def full_digest(d: str, bf: bool = False) -> str:
                return hashlib.sha256(f'{d}\0{side_fp}\0{"1" if bf else "0"}'.encode()).hexdigest()

            da, db, dc = sha_digest(ka), sha_digest(kb), sha_digest(kc)
            fda, fdb = full_digest(da), full_digest(db)

            cas_cur = root / 'cas-new.db'
            cas_old = root / 'cas-old.db'
            s_cur = shader_cache.Store(str(cas_cur)); s_cur.close()
            s_old = shader_cache.Store(str(cas_old))
            # Shader A: complete mac+ios full cache + shader/
            meta_a = {
                'targets': ['ios', 'mac'],
                'files': {
                    'mac': [f'{ka}_b.json', f'{ka}_b.metal', f'{ka}_b.metallib'],
                    'ios': [f'{ka}_b.json', f'{ka}_b.metallib', f'{ka}_bp.metallib'],
                },
                'refl': {'dm_ctl': ka, 'stage': 'ps'},
                'stats': {},
                'logs': [],
            }
            s_old.put(f'full/{fda}/meta.json', json.dumps(meta_a).encode())
            for lbl, fnames in meta_a['files'].items():
                for fn in fnames:
                    s_old.put(f'full/{fda}/{lbl}/{fn}', b'A')
            s_old.put(f'shader/{da}/mac/{ka}_b.json', b'{}')
            s_old.put(f'shader/{da}/mac/{ka}_b.metal', b'M')
            s_old.put(f'shader/{da}/mac/{ka}_b.metallib', b'L')
            s_old.put(f'shader/{da}/ios/{ka}_b.json', b'{}')
            s_old.put(f'shader/{da}/ios/{ka}_b.metallib', b'L')

            # Shader B: ios-only full cache + ios-only shader/ (no mac metallib)
            meta_b = {
                'targets': ['ios'],
                'files': {
                    'mac': [f'{kb}_b.json', f'{kb}_b.metal'],
                    'ios': [f'{kb}_b.json', f'{kb}_b.metallib'],
                },
                'refl': {'dm_ctl': kb, 'stage': 'ps'},
                'stats': {},
                'logs': [],
            }
            s_old.put(f'full/{fdb}/meta.json', json.dumps(meta_b).encode())
            for lbl, fnames in meta_b['files'].items():
                for fn in fnames:
                    s_old.put(f'full/{fdb}/{lbl}/{fn}', b'B')
            s_old.put(f'shader/{db}/mac/{kb}_b.json', b'{}')
            s_old.put(f'shader/{db}/mac/{kb}_b.metal', b'M')
            s_old.put(f'shader/{db}/ios/{kb}_b.json', b'{}')
            s_old.put(f'shader/{db}/ios/{kb}_b.metallib', b'L')

            # Shader C: shader/ only (both mac & ios) — simulates SIDE_FP change -> base hit
            s_old.put(f'shader/{dc}/mac/{kc}_b.json', b'{}')
            s_old.put(f'shader/{dc}/mac/{kc}_b.metal', b'M')
            s_old.put(f'shader/{dc}/mac/{kc}_b.metallib', b'L')
            s_old.put(f'shader/{dc}/ios/{kc}_b.json', b'{}')
            s_old.put(f'shader/{dc}/ios/{kc}_b.metallib', b'L')

            # Shader D: miss with older code_fp in index/
            s_old.put(f'index/{kd}.json', json.dumps({'digest': '0' * 64, 'rule_fp': 'r', 'code_fp': 'old_code'}).encode())
            s_old.close()

            def run_cc(targets):
                out_json = root / f'cc_{"_".join(targets)}.json'
                spec = {
                    'dm_dir': str(dm_dir),
                    'keys': [ka, kb, kc, kd],
                    'loc': {k: 'ps_0.bin' for k in (ka, kb, kc, kd)},
                    'tool_fp': tool_fp,
                    'code_fp': code_fp,
                    'side_fp': side_fp,
                    'bf_want': [],
                    'profile_rows': prof,
                    'cas_db': str(cas_cur),
                    'cas_dbs': [str(cas_cur), str(cas_old)],
                    'labels': ['mac', 'ios'],
                    'targets': targets,
                    'out_json': str(out_json),
                }
                r = _fast_spec('cache-check', spec)
                self.assertEqual(r.returncode, 0, r.stderr)
                return json.loads(out_json.read_text())

            # 1) iOS-only targets: A and B are full_hits (A's mac files omit metallib); C is base hit; D is miss
            res_ios = run_cc(['ios'])
            self.assertEqual(set(res_ios['full_hits'].keys()), {ka, kb})
            self.assertEqual(res_ios['full_hits'][ka]['db'], 1)
            self.assertEqual(res_ios['full_hits'][ka]['files']['mac'], [f'{ka}_b.json', f'{ka}_b.metal'])
            self.assertEqual(res_ios['full_hits'][ka]['files']['ios'], [f'{ka}_b.json', f'{ka}_b.metallib', f'{ka}_bp.metallib'])
            self.assertEqual(res_ios['hits'], [kc])
            self.assertEqual(res_ios['reasons'][kd], 'code fingerprint changed: all rebuilt')
            self.assertEqual(res_ios['stats']['hit'], 3)

            # 2) Expanded targets [mac, ios]: A is full_hit (with mac metallib), B misses both, C is base hit
            res_both = run_cc(['mac', 'ios'])
            self.assertEqual(set(res_both['full_hits'].keys()), {ka})
            self.assertIn(f'{ka}_b.metallib', res_both['full_hits'][ka]['files']['mac'])
            self.assertEqual(res_both['hits'], [kc])
            self.assertNotIn(kb, res_both['full_hits'])
            self.assertNotIn(kb, res_both['hits'])

    def test_shader_pack_multi_db_and_chain_rewrite(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            db0, db1 = root / 'cas0.db', root / 'cas1.db'
            shared_lib = b'MTLB' + b'X' * 512
            s0 = shader_cache.Store(str(db0))
            s0.put('full/d0/ios/0000000000000001_b.metallib', shared_lib)
            s0.put('full/d0/ios/0000000000000001_b.json', b'{"key":"1_b","chain":"old000000000","stage":"ps"}')
            s0.close()
            s1 = shader_cache.Store(str(db1))
            s1.put('full/d1/ios/0000000000000002_b.metallib', shared_lib)
            s1.put('full/d1/ios/0000000000000002_b.json', b'{"key":"2_b","chain":"old111111111","stage":"ps"}')
            s1.put('stage/x/ios/_b_build.json', b'[{"key":"1","chain":"keepme"}]')
            s1.close()

            dst = root / 'multi.img'
            r = _fast_spec('shader-pack', {
                'dst': str(dst),
                'compress': True,
                'level': 3,
                'cas_dbs': [str(db0), str(db1)],
                'chain_rewrite': 'newchain1234',
                'entries': {
                    '0000000000000001_b.metallib': {'cas': 'full/d0/ios/0000000000000001_b.metallib', 'db': 0, 'share': 'same'},
                    '0000000000000001_b.json': {'cas': 'full/d0/ios/0000000000000001_b.json', 'db': 0},
                    '0000000000000002_b.metallib': {'cas': 'full/d1/ios/0000000000000002_b.metallib', 'db': 1, 'share': 'same'},
                    '0000000000000002_b.json': {'cas': 'full/d1/ios/0000000000000002_b.json', 'db': 1},
                    '_b_build.json': {'cas': 'stage/x/ios/_b_build.json', 'db': 1},
                },
            })
            self.assertEqual(r.returncode, 0, r.stderr)
            im = romfs.Image(str(dst))
            # Shared metallibs deduplicated to identical offset/size
            self.assertEqual(im.entry(im.find('0000000000000001_b.metallib'))[:2],
                             im.entry(im.find('0000000000000002_b.metallib'))[:2])
            self.assertEqual(json.loads((romfs.Path(str(dst)) / '0000000000000001_b.json').read_text())['chain'], 'newchain1234')
            self.assertEqual(json.loads((romfs.Path(str(dst)) / '0000000000000002_b.json').read_text())['chain'], 'newchain1234')
            # _b_build.json must NOT be rewritten
            self.assertEqual((romfs.Path(str(dst)) / '_b_build.json').read_bytes(), b'[{"key":"1","chain":"keepme"}]')

    def test_shader_pack_lazy_cas_dbs_and_reflection_only_chain_rewrite(self):
        import shader_stage  # noqa: E402
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            db0 = root / 'cas0.db'
            s0 = shader_cache.Store(str(db0))
            s0.put('full/d0/ios/0000000000000001_b.json', b'{"key":"1_b","chain":"old000000000","stage":"ps"}')
            s0.put('stage/x/ios/meta_notes.json', b'{"chain":"keep_non_refl"}')
            s0.close()

            dst = root / 'lazy.img'
            # Index 1 does not exist on disk, but no entry references db: 1 — shader-pack must succeed lazily.
            r = _fast_spec('shader-pack', {
                'dst': str(dst),
                'compress': True,
                'level': 3,
                'cas_dbs': [str(db0), str(root / 'does_not_exist.db')],
                'chain_rewrite': 'newchain9999',
                'entries': {
                    '0000000000000001_b.json': {'cas': 'full/d0/ios/0000000000000001_b.json', 'db': 0},
                    'meta_notes.json': {'cas': 'stage/x/ios/meta_notes.json', 'db': 0},
                },
            })
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(json.loads((romfs.Path(str(dst)) / '0000000000000001_b.json').read_text())['chain'], 'newchain9999')
            # Non-reflection JSON must NOT have its chain rewritten (parity between Rust and Python)
            self.assertEqual((romfs.Path(str(dst)) / 'meta_notes.json').read_bytes(), b'{"chain":"keep_non_refl"}')
            self.assertEqual(
                shader_stage.rewrite_json_if_needed('meta_notes.json', b'{"chain":"keep_non_refl"}', 'newchain9999'),
                b'{"chain":"keep_non_refl"}',
            )
            self.assertEqual(
                shader_stage.rewrite_json_if_needed('0000000000000001_b.json', b'{"chain":"old"}', 'newchain9999'),
                b'{"chain":"newchain9999"}',
            )

    def test_shader_tables_parity(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / 'b-aabbccddeeff'
            lib.mkdir()
            (lib / 'inputs.tsv').write_text('game\t0100000000000000\ninputs\t112233445566\n')
            samples = [
                # Bounded c1 + bounded cbuf + unwritten sbuf
                (
                    '0000000000000001',
                    'struct set0 { constant c1_t* vp_c1 [[id(0)]]; constant u0_t* u0 [[id(1)]]; device s0_t* s0 [[id(2)]]; };\n'
                    'void f(constant set0& spvDescriptorSet0) {\n'
                    '  uint _1 = 2u;\n'
                    '  auto a = (*spvDescriptorSet0.vp_c1)._m0[_1];\n'
                    '  auto b = (*spvDescriptorSet0.u0)._m0[3];\n'
                    '  auto c = (*spvDescriptorSet0.s0)._m0[0];\n'
                    '}\n',
                    {'c1': '00' * 128, 'bindings': [
                        {'kind': dmsh_abi.KIND_CBUF, 'reg': 0, 'msl_name': 'u0'},
                        {'kind': dmsh_abi.KIND_SBUF, 'reg': 1, 'msl_name': 's0'},
                    ]},
                ),
                # Unbounded c1 + written sbuf
                (
                    '0000000000000002',
                    'struct set0 { constant c1_t* fp_c1 [[id(0)]]; device s1_t* s1 [[id(1)]]; };\n'
                    'void f(constant set0& spvDescriptorSet0, uint idx) {\n'
                    '  auto a = (*spvDescriptorSet0.fp_c1)._m0[idx];\n'
                    '  (*spvDescriptorSet0.s1)._m0[0] = 1.0;\n'
                    '}\n',
                    {'c1': '00' * 16, 'bindings': [
                        {'kind': dmsh_abi.KIND_SBUF, 'reg': 2, 'msl_name': 's1'},
                    ]},
                ),
                # Masked c1 (bounded)
                (
                    '0000000000000003',
                    'void f(constant set0& spvDescriptorSet0, uint x) {\n'
                    '  auto a = (*spvDescriptorSet0.cp_c1)._m0[x & 3u];\n'
                    '}\n',
                    {'c1': '00' * 16, 'bindings': []},
                ),
                # Overflow/narrowing cases matching test_table_scans.py (must all be rejected)
                (
                    '0000000000000004',
                    'kernel void main0(constant set0& spvDescriptorSet0, uint tid) {\n'
                    '  int _10 = int(tid) & 65535;\n'
                    '  int _11 = _10 * 65536;\n'
                    '  int _12 = min(_11, 15);\n'
                    '  auto v = (*spvDescriptorSet0.cp_c1)._m0[_12] + (*spvDescriptorSet0.cp_c4)._m0[_12];\n'
                    '}\n',
                    {'c1': '', 'bindings': [{'kind': dmsh_abi.KIND_CBUF, 'reg': 4, 'msl_name': 'cp_c4'}]},
                ),
                (
                    '0000000000000005',
                    'kernel void main0(constant set0& spvDescriptorSet0, uint tid) {\n'
                    '  int _10 = int(tid) & 65535;\n'
                    '  int _11 = int(short(_10));\n'
                    '  int _12 = min(_11, 15);\n'
                    '  auto v = (*spvDescriptorSet0.cp_c1)._m0[_12] + (*spvDescriptorSet0.cp_c4)._m0[_12];\n'
                    '}\n',
                    {'c1': '', 'bindings': [{'kind': dmsh_abi.KIND_CBUF, 'reg': 4, 'msl_name': 'cp_c4'}]},
                ),
                (
                    '0000000000000006',
                    'kernel void main0(constant set0& spvDescriptorSet0, uint tid) {\n'
                    '  uint _10 = tid;\n'
                    '  int _11 = int(_10);\n'
                    '  int _12 = min(_11, 15);\n'
                    '  auto v = (*spvDescriptorSet0.cp_c1)._m0[_12] + (*spvDescriptorSet0.cp_c4)._m0[_12];\n'
                    '}\n',
                    {'c1': '', 'bindings': [{'kind': dmsh_abi.KIND_CBUF, 'reg': 4, 'msl_name': 'cp_c4'}]},
                ),
                (
                    '0000000000000007',
                    'kernel void main0(constant set0& spvDescriptorSet0, uint tid) {\n'
                    '  uint _10 = tid & 15u;\n'
                    '  uint _12 = ((_10 - 1u) >> 1u) + 1u;\n'
                    '  auto v = (*spvDescriptorSet0.cp_c1)._m0[_12] + (*spvDescriptorSet0.cp_c4)._m0[_12];\n'
                    '}\n',
                    {'c1': '', 'bindings': [{'kind': dmsh_abi.KIND_CBUF, 'reg': 4, 'msl_name': 'cp_c4'}]},
                ),
            ]
            for k, msl, refl in samples:
                (lib / f'{k}_b.metal').write_text(msl)
                (lib / f'{k}_b.json').write_text(json.dumps(refl))

            c1_rust, cb_rust = root / 'c1_rust.tsv', root / 'cb_rust.tsv'
            r = _fast_run([
                'shader-tables', '--lib', str(lib),
                '--c1-out', str(c1_rust), '--cb-out', str(cb_rust),
                '--kind-cbuf', str(dmsh_abi.KIND_CBUF), '--kind-sbuf', str(dmsh_abi.KIND_SBUF),
            ], capture=True)
            self.assertEqual(r.returncode, 0, r.stderr)

            # Python reference
            py_c1 = [k for k, msl, refl in samples if c1_guard.unproven_in(msl, json.dumps(refl).encode())]
            c1_py = root / 'c1_py.tsv'
            c1_guard.write_table(str(lib), str(c1_py), py_c1)
            self.assertEqual(c1_rust.read_text(), c1_py.read_text())

            py_cb = []
            for k, msl, refl in samples:
                t = cb_extent.tokens(json.dumps(refl).encode(), msl.encode())
                if t:
                    py_cb.append(f'{k}\t{t}')
            cb_py = root / 'cb_py.tsv'
            cb_extent.write_table(str(lib), str(cb_py), [
                '# shader key, then reg:bytes for each uniform slot whose reads stay inside its first bytes, and s<reg> for each storage slot it never writes (cb_extent.py)',
                *py_cb,
            ])
            self.assertEqual(cb_rust.read_text(), cb_py.read_text())

    def test_pso_digest_and_materialize(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / 'b-001122334455'
            lib.mkdir()
            blobs = {
                '0000000000000001_b': b'hello metallib 1' * 16,
                '0000000000000002_b': b'hello metallib 2' * 16,
            }
            for stem, b in blobs.items():
                (lib / f'{stem}.metallib').write_bytes(b)
            img = root / 'b-001122334455.img'
            shader_lib.pack(str(lib))
            self.assertTrue(img.is_file())

            libs_json = root / 'libs.json'
            libs_json.write_text(json.dumps(list(blobs.keys())))
            out_json = root / 'digests.json'
            r = _fast_run(['pso-digest', '--msl', str(img), '--libs-json', str(libs_json), '--out', str(out_json)], capture=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            got = json.loads(out_json.read_text())
            want = {k: hashlib.sha256(v).hexdigest() for k, v in blobs.items()}
            self.assertEqual(got, want)

            want_hashes = root / 'want.json'
            want_hashes.write_text(json.dumps([want['0000000000000001_b'].upper()]))
            mat_dir = root / 'mat'
            rm = _fast_run(['pso-materialize', '--msl', str(img), '--want-json', str(want_hashes), '--out-dir', str(mat_dir)], capture=True)
            self.assertEqual(rm.returncode, 0, rm.stderr)
            h = want['0000000000000001_b'].upper()
            self.assertEqual((mat_dir / f'{h}.metallib').read_bytes(), blobs['0000000000000001_b'])

    def test_pack_ipa_and_reuse(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / 'DmIOS.app'
            app.mkdir()
            (app / 'DmIOS').write_bytes(b'binary' * 1000)
            os.chmod(app / 'DmIOS', 0o755)
            (app / 'Info.plist').write_bytes(b'plist' * 200)
            os.symlink('Info.plist', app / 'link.plist')
            out = root / 'test.ipa'
            r = _fast_run(['pack-ipa', str(out), f'Payload/DmIOS.app={app}'], capture=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn('pack: ', r.stdout)
            self.assertIn('packed: ', r.stdout)
            with zipfile.ZipFile(out) as z:
                self.assertIsNone(z.testzip())
                self.assertEqual(z.read('Payload/DmIOS.app/DmIOS'), b'binary' * 1000)
                self.assertEqual(z.read('Payload/DmIOS.app/Info.plist'), b'plist' * 200)
            # Repeat pack exercises reuse
            r2 = _fast_run(['pack-ipa', str(out), f'Payload/DmIOS.app={app}'], capture=True)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn('reused 2 files', r2.stdout)

    def test_nso_scan_zero_false_negatives(self):
        from capstone import Cs, CS_ARCH_ARM64, CS_MODE_ARM
        import re
        words = [
            0xd503201f,  # nop
            0x8b010012,  # add x18, x0, x1
            0x8b010240,  # add x0, x18, x1
            0x8b120020,  # add x0, x1, x18
            0x8b020020,  # add x0, x1, x2
            0xf9400012,  # ldr x18, [x0]
            0xf9400640,  # ldr x0, [x18, #8]
            0x29444a41,  # ldp w1, w18, [x18, #0x20]
            0xa9004a52,  # stp x18, x18, [x18]
            0xd4000001,  # svc #0
            0xd53bd060,  # mrs x0, tpidrro_el0
            0xd53be040,  # mrs x0, cntvct_el0
            0xd2800012,  # mov x18, #0
            0xb4000052,  # cbz x18, +8
            0x37000052,  # tbnz w18, #0, +8
            0x90000012,  # adrp x18, #0
            0xd1001240,  # sub x0, x18, #4
            0xf1000640,  # subs x0, x18, #1
            0xd360fe42,  # lsr x2, x18, #32
            0xd37e7e51,  # ubfiz x17, x18, #2, #32
            0x93407e40,  # sxtw x0, w18
            0xd61f0240,  # br x18
            0xd63f0240,  # blr x18
            0xd65f0240,  # ret x18
            0x4c007240,  # st1 {v0.16b}, [x18]
            0xc87f0640,  # ldxp x0, x1, [x18]
            0x4812fc01,  # stlxrh w18, w1, [x0]
            0x9b014800,  # madd x0, x0, x1, x18
        ]
        raw = b''.join(struct.pack('<I', w) for w in words)
        with tempfile.TemporaryDirectory() as td:
            img_p = Path(td) / 'img.bin'
            out_p = Path(td) / 'scan.json'
            img_p.write_bytes(raw)
            r = _fast_run(['nso-scan', '--image', str(img_p), '--ranges', f'0:{len(raw)}', '--out', str(out_p)], capture=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            cands = set(json.loads(out_p.read_text())['x18_candidates'])
            md = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
            r18 = re.compile(r'\b[xw]18\b')
            truth = {addr for addr, _, _, op in md.disasm_lite(raw, 0) if r18.search(op)}
            self.assertTrue(truth.issubset(cands), f'missed: {truth - cands}')
            filtered = {a for a in cands if any(r18.search(op) for _, _, _, op in md.disasm_lite(raw[a:a + 4], a))}
            self.assertEqual(filtered, truth)
            data = json.loads(out_p.read_text())
            self.assertEqual(data['svc'], [[9 * 4, 0]])
            self.assertEqual(data['tpidrro_r'], [10 * 4])
            self.assertEqual(data['cntvct'], [[11 * 4, 0]])

    def test_pso_index_and_extract_parity(self):
        import pso_offline as po

        def tag(name: bytes, data: bytes) -> bytes:
            return name + struct.pack('<H', len(data)) + data

        def make_mtlb(funcs, tail: bytes = b'') -> bytes:
            fl = struct.pack('<I', len(funcs))
            for name, _, hbytes in funcs:
                body = tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0') + tag(b'HASH', hbytes) + b'ENDT'
                fl += struct.pack('<I', 4 + len(body)) + body
            pm = b''
            for _, consts, _ in funcs:
                cnst = struct.pack('<H', len(consts)) + b''.join(
                    c.encode() + b'\0\x35' + struct.pack('<H', 216 if c == 'dm_border_off' else 218) + b'\0'
                    for c in consts
                )
                body = (tag(b'CNST', cnst) if consts else b'') + b'ENDT'
                pm += struct.pack('<I', len(body)) + body
            fo = 0x58
            po_off = fo + len(fl)
            head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, len(fl), po_off, len(pm))
            head += b'\0' * (fo - len(head))
            return head + fl + pm + tail + b'BC\xc0\xde'

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / 'b-001122334455'
            lib.mkdir()
            multi = make_mtlb(
                [
                    ('z_first', ('dm_border_off',), b'\xaa\xbb\xcc\xdd'),
                    ('a_second', ('dm_border_off', 'dm_pool_mark_off'), b'\x11\x22\x33\x44'),
                ],
                tail=b'air.vertex_output user(locn7) user(locn2) user(locn7)',
            )
            plain = make_mtlb([('main0', (), b'\x01\x02\x03\x04')])
            corrupt = b'not-a-metallib-blob'
            (lib / 'multi_bp.metallib').write_bytes(multi)
            (lib / 'plain_b.metallib').write_bytes(plain)
            (lib / 'corrupt_b.metallib').write_bytes(corrupt)
            (lib / 'multi_b.json').write_text(json.dumps({'chain': '001122334455', 'entry': 'z_first'}))
            (lib / 'bad_b.json').write_text('{broken json')
            # exFAT AppleDouble & partial temp detritus must be ignored in directory mode.
            (lib / '._ghost_b.metallib').write_bytes(b'\x00\x05\x16\x07appledouble')
            (lib / '._ghost_b.json').write_bytes(b'\x00\x05\x16\x07appledouble')
            (lib / 'partial_b.metallib.tmp-99').write_bytes(b'partial')

            # Pack image before testing folder (shader_lib.pack removes folder, so pack a copy).
            lib_copy = root / 'pack_src' / 'b-001122334455'
            lib_copy.mkdir(parents=True)
            for name in ('multi_bp.metallib', 'plain_b.metallib', 'corrupt_b.metallib', 'multi_b.json', 'bad_b.json'):
                (lib_copy / name).write_bytes((lib / name).read_bytes())
            self.assertTrue(shader_lib.pack(str(lib_copy)))
            img = lib_copy.parent / 'b-001122334455.img'
            self.assertTrue(img.is_file())

            for label, target in (('dir', lib), ('img', img)):
                with self.subTest(target=label):
                    out_json = root / f'index_{label}.json'
                    r = _fast_run(['pso-index', '--msl', str(target), '--out', str(out_json)], capture=True, check=False)
                    self.assertEqual(r.returncode, 0, r.stderr)
                    idx = json.loads(out_json.read_text())
                    mlibs = idx['metallibs']
                    self.assertEqual(set(mlibs.keys()), {'multi_bp', 'plain_b', 'corrupt_b'})
                    self.assertEqual(mlibs['multi_bp']['sha256'], hashlib.sha256(multi).hexdigest())
                    # Exact non-alphabetical MTLB order preserved for needs_cut.
                    self.assertEqual(
                        mlibs['multi_bp']['constants'],
                        [['z_first', ['dm_border_off']], ['a_second', ['dm_border_off', 'dm_pool_mark_off']]],
                    )
                    self.assertEqual(
                        mlibs['multi_bp']['hashes'],
                        [['z_first', 'aabbccdd'], ['a_second', '11223344']],
                    )
                    self.assertEqual(mlibs['multi_bp']['user_locs'], [2, 7])
                    self.assertEqual(mlibs['plain_b']['constants'], [['main0', []]])
                    self.assertIsNone(mlibs['plain_b']['user_locs'])
                    self.assertEqual(mlibs['corrupt_b']['sha256'], hashlib.sha256(corrupt).hexdigest())
                    self.assertIsNone(mlibs['corrupt_b']['constants'])
                    self.assertIsNone(mlibs['corrupt_b']['hashes'])
                    self.assertEqual(idx['reflections'], {'multi_b.json': {'chain': '001122334455', 'entry': 'z_first'}})
                    # Differential parity against pure-Python pso_offline helpers.
                    self.assertEqual(
                        dict((k, tuple(v)) for k, v in mlibs['multi_bp']['constants']),
                        po.constants(lib / 'multi_bp.metallib'),
                    )
                    self.assertEqual(
                        dict(mlibs['multi_bp']['hashes']),
                        po.functions(lib / 'multi_bp.metallib', hashes=True),
                    )
                    self.assertEqual(set(mlibs['multi_bp']['user_locs']), po.user_locations(lib / 'multi_bp.metallib'))

                    # pso-extract parity + skip existing on repeat.
                    names_json = root / f'names_{label}.json'
                    names_json.write_text(json.dumps(['multi_bp', 'plain_b', 'missing_b']))
                    ext_dir = root / f'ext_{label}'
                    re1 = _fast_run(
                        ['pso-extract', '--msl', str(target), '--names-json', str(names_json), '--out-dir', str(ext_dir)],
                        capture=True,
                        check=False,
                    )
                    self.assertEqual(re1.returncode, 0, re1.stderr)
                    self.assertEqual(json.loads(re1.stdout)['extracted'], 2)
                    self.assertEqual((ext_dir / 'multi_bp.metallib').read_bytes(), multi)
                    self.assertEqual((ext_dir / 'plain_b.metallib').read_bytes(), plain)
                    self.assertFalse((ext_dir / 'missing_b.metallib').exists())
                    re2 = _fast_run(
                        ['pso-extract', '--msl', str(target), '--names-json', str(names_json), '--out-dir', str(ext_dir)],
                        capture=True,
                        check=False,
                    )
                    self.assertEqual(re2.returncode, 0, re2.stderr)
                    self.assertEqual(json.loads(re2.stdout)['extracted'], 0)

    def test_pso_index_survives_corrupt_mtlb_huge_count(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib = root / 'b-001122334455'
            lib.mkdir()
            fo = 0x58
            po_off = fo + 4
            head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, 4, po_off, 0)
            head += b'\0' * (fo - len(head)) + struct.pack('<I', 0xFFFFFFFF)
            (lib / 'huge_b.metallib').write_bytes(head)
            out_json = root / 'idx.json'
            r = _fast_run(['pso-index', '--msl', str(lib), '--out', str(out_json)], capture=True, check=False)
            self.assertEqual(r.returncode, 0, r.stderr)
            entry = json.loads(out_json.read_text())['metallibs']['huge_b']
            self.assertIsNone(entry['constants'])
            self.assertIsNone(entry['hashes'])


if __name__ == '__main__':
    unittest.main()
