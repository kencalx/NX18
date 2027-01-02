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
            # FP/SIMD-18 and immediate-18 false-positive traps that fARM64 must filter out:
            0x1e212812,  # fadd s18, s0, s1
            0x1e612812,  # fadd d18, d0, d1
            0xfd400012,  # ldr d18, [x0]
            0x3dc00012,  # ldr q18, [x0]
            0xad004ff2,  # stp q18, q19, [sp]
            0x4e21cc12,  # fmla v18.4s, v0.4s, v1.4s
            0xa94907e0,  # ldp x0, x1, [sp, #0x90] (imm7 = 18)
            0xd352fc20,  # lsr x0, x1, #18
            0x91004820,  # add x0, x1, #0x12
        ]
        fp_trap_start = (len(words) - 9) * 4
        fp_trap_addrs = {fp_trap_start + 4 * k for k in range(9)}
        # Add 10,000 deterministic mixed/fuzz AArch64 words (spanning major A64 families + random encodings
        # with register 18 injected across operand bitfields) to prove 0 false negatives vs Capstone.
        rng = 0x18A64F00
        base_templates = (
            0x8b000000, 0xcb000000, 0x91000000, 0xd1000000,
            0xf9400000, 0xf9000000, 0xa9400000, 0xa9000000,
            0x9b000000, 0xd3400000, 0xaa000000, 0x1e202800,
            0x4e20cc00, 0xf8606800, 0xc85f7c00, 0xd61f0000,
        )
        for i in range(10_000):
            rng = (rng * 1664525 + 1013904223) & 0xFFFFFFFF
            if i % 2 == 0:
                tmpl = base_templates[i % len(base_templates)]
                w = tmpl | (rng & 0x001FFFFF)
                # Frequently place 18 in Rd, Rn, Rt2, or Rm
                shift = (0, 5, 10, 16)[i % 4]
                w = (w & ~(0x1F << shift)) | (18 << shift)
            else:
                w = rng
            words.append(w)
        raw = b''.join(struct.pack('<I', w) for w in words)
        with tempfile.TemporaryDirectory() as td:
            img_p = Path(td) / 'img.bin'
            out_p = Path(td) / 'scan.json'
            img_p.write_bytes(raw)
            r = _fast_run(['nso-scan', '--image', str(img_p), '--ranges', f'0:{len(raw)}', '--out', str(out_p)], capture=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            cands = set(json.loads(out_p.read_text())['x18_candidates'])
            self.assertTrue(
                fp_trap_addrs.isdisjoint(cands),
                f'fARM64 failed to reject FP/SIMD-18 or imm-18 traps: {sorted(fp_trap_addrs & cands)}',
            )
            md = Cs(CS_ARCH_ARM64, CS_MODE_ARM)
            r18 = re.compile(r'\b[xw]18\b')
            truth = {
                addr
                for addr in range(0, len(raw), 4)
                for _, _, _, op in md.disasm_lite(raw[addr:addr + 4], addr)
                if r18.search(op)
            }
            self.assertGreater(len(truth), 500)
            self.assertTrue(truth.issubset(cands), f'missed: {sorted(truth - cands)[:10]}')
            filtered = {a for a in cands if any(r18.search(op) for _, _, _, op in md.disasm_lite(raw[a:a + 4], a))}
            self.assertEqual(filtered, truth)
            data = json.loads(out_p.read_text())
            self.assertEqual(data['svc'][0], [9 * 4, 0])
            self.assertIn(10 * 4, data['tpidrro_r'])
            self.assertIn([11 * 4, 0], data['cntvct'])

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

    def test_rspirv_single_lane_and_flatten_sets_parity(self):
        import dmsh_geometry
        import dmsh_ios_offline

        def _inst(op: int, *args: int) -> list[int]:
            return [((len(args) + 1) << 16) | op, *args]

        def _str_words(s: str) -> list[int]:
            b = s.encode('utf-8') + b'\x00'
            while len(b) % 4:
                b += b'\x00'
            return list(struct.unpack(f'<{len(b) // 4}I', b))

        # 1. Synthetic VS with subgroup builtins (missing uvec4 type to test synthesis),
        #    GroupNonUniformElect/Shuffle, and a dead OpIAdd chain.
        words = [0x07230203, 0x00010300, 0, 20, 0]
        words += _inst(17, 1)    # OpCapability Shader
        words += _inst(17, 61)   # OpCapability GroupNonUniform
        words += _inst(17, 65)   # OpCapability GroupNonUniformShuffle
        words += _inst(10, *_str_words('SPV_KHR_shader_ballot'))  # OpExtension
        words += _inst(14, 0, 1)  # OpMemoryModel Logical GLSL450
        words += _inst(15, 0, 5, *_str_words('main'), 8)  # OpEntryPoint Vertex %5 "main" %8
        words += _inst(5, 8, *_str_words('gl_SubgroupInvocationID'))  # OpName
        words += _inst(71, 8, 11, 41)  # OpDecorate %8 BuiltIn SubgroupLocalInvocationId
        words += _inst(19, 1)     # %1 = OpTypeVoid
        words += _inst(33, 2, 1)  # %2 = OpTypeFunction %1
        words += _inst(21, 3, 32, 0)  # %3 = OpTypeInt 32 0 (uint)
        words += _inst(32, 4, 1, 3)   # %4 = OpTypePointer Input %3
        words += _inst(59, 4, 8, 1)   # %8 = OpVariable %4 Input
        words += _inst(43, 3, 9, 3)   # %9 = OpConstant %3 3 (Subgroup scope)
        words += _inst(43, 3, 10, 0)  # %10 = OpConstant %3 0
        words += _inst(54, 1, 5, 0, 2)  # %5 = OpFunction %1 None %2
        words += _inst(248, 6)    # %6 = OpLabel
        words += _inst(61, 3, 11, 8)  # %11 = OpLoad %3 %8
        words += _inst(345, 3, 12, 9, 11, 10)  # %12 = OpGroupNonUniformShuffle %3 %9 %11 %10
        words += _inst(128, 3, 13, 12, 10)     # %13 = OpIAdd %3 %12 %10 (dead pure SSA)
        words += _inst(83, 3, 14, 13)          # %14 = OpCopyObject %3 %13 (dead pure SSA)
        words += _inst(253)       # OpReturn
        words += _inst(56)        # OpFunctionEnd
        vs_spv = struct.pack(f'<{len(words)}I', *words)

        # 2. Synthetic geometry compute shader with sets 0, 1, 2.
        gwords = [0x07230203, 0x00010300, 0, 16, 0]
        gwords += _inst(17, 1)
        gwords += _inst(14, 0, 1)
        gwords += _inst(15, 5, 5, *_str_words('main'))
        gwords += _inst(71, 8, 34, 0)
        gwords += _inst(71, 8, 33, 2)
        gwords += _inst(71, 9, 34, 1)
        gwords += _inst(71, 9, 33, 3)
        gwords += _inst(71, 10, 34, 2)
        gwords += _inst(71, 10, 33, 4)
        gwords += _inst(19, 1)
        gwords += _inst(33, 2, 1)
        gwords += _inst(21, 3, 32, 0)
        gwords += _inst(30, 4, 3)
        gwords += _inst(32, 6, 12, 4)
        gwords += _inst(59, 6, 8, 12)
        gwords += _inst(59, 6, 9, 12)
        gwords += _inst(59, 6, 10, 12)
        gwords += _inst(54, 1, 5, 0, 2)
        gwords += _inst(248, 7)
        gwords += _inst(253)
        gwords += _inst(56)
        gs_spv = struct.pack(f'<{len(gwords)}I', *gwords)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            vs_in = root / 'vs.spv'
            vs_out = root / 'vs_out.spv'
            vs_dce = root / 'vs_dce.spv'
            vs_in.write_bytes(vs_spv)

            r1 = _fast_run(
                ['spv-transform', '--input', str(vs_in), '--out', str(vs_out), '--single-lane'],
                capture=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue(json.loads(r1.stdout)['single_lane_changed'])
            py_vs, py_changed = dmsh_ios_offline._spv_single_lane_py_bytes(vs_spv)
            self.assertTrue(py_changed)
            self.assertEqual(vs_out.read_bytes(), py_vs)

            r_dce = _fast_run(
                ['spv-transform', '--input', str(vs_out), '--out', str(vs_dce), '--dce'],
                capture=True,
            )
            self.assertEqual(r_dce.returncode, 0, r_dce.stderr)
            self.assertLess(vs_dce.stat().st_size, vs_out.stat().st_size)

            gs_in = root / 'gs.spv'
            gs_py = root / 'gs_py.spv'
            gs_rs = root / 'gs_rs.spv'
            gs_in.write_bytes(gs_spv)
            gs_py.write_bytes(gs_spv)
            dmsh_geometry.flatten_sets(str(gs_py))

            r2 = _fast_run(
                ['spv-transform', '--input', str(gs_in), '--out', str(gs_rs), '--flatten-sets'],
                capture=True,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(gs_rs.read_bytes(), gs_py.read_bytes())

            r3 = _fast_run(['spv-inspect', '--input', str(gs_rs)], capture=True)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            info = json.loads(r3.stdout)
            self.assertEqual(
                [(b['set'], b['binding']) for b in info['bindings']],
                [(0, 2), (0, 10003), (0, 11004)],
            )

    def test_meshopt_rs_vertex_cache_and_unstripify(self):
        # Build a cache-hostile scrambled 16x16 grid mesh (u16 indices).
        grid = 16
        stride = grid + 1
        tris: list[tuple[int, int, int]] = []
        for y in range(grid):
            for x in range(grid):
                v00 = y * stride + x
                v10 = v00 + 1
                v01 = v00 + stride
                v11 = v01 + 1
                tris.append((v00, v10, v11))
                tris.append((v00, v11, v01))
        scrambled: list[int] = []
        idx = 0
        for _ in range(len(tris)):
            scrambled.extend(tris[idx])
            idx = (idx + 37) % len(tris)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            in_u16 = root / 'grid.u16.bin'
            out_u16 = root / 'grid_opt.u16.bin'
            in_u16.write_bytes(struct.pack(f'<{len(scrambled)}H', *scrambled))

            r1 = _fast_run(
                [
                    'mesh-opt',
                    '--input', str(in_u16),
                    '--out', str(out_u16),
                    '--u16-indices',
                    '--vertex-count', str(stride * stride),
                ],
                capture=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            stats = json.loads(r1.stdout)
            self.assertEqual(stats['triangles'], len(tris))
            self.assertLess(stats['acmr_after'], stats['acmr_before'])

            out_vals = list(struct.unpack(f'<{len(scrambled)}H', out_u16.read_bytes()))
            self.assertEqual(
                sorted(zip(scrambled[0::3], scrambled[1::3], scrambled[2::3])),
                sorted(zip(out_vals[0::3], out_vals[1::3], out_vals[2::3])),
            )

            # Unstripify u32 triangle strip with 0xFF restart index.
            strip = [0, 1, 2, 3, 0xFF, 4, 5, 6, 7]
            in_strip = root / 'strip.u32.bin'
            out_strip = root / 'strip_tris.u32.bin'
            in_strip.write_bytes(struct.pack(f'<{len(strip)}I', *strip))
            r2 = _fast_run(
                [
                    'mesh-opt',
                    '--input', str(in_strip),
                    '--out', str(out_strip),
                    '--unstripify',
                    '--restart-index', str(0xFF),
                ],
                capture=True,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)
            s2 = json.loads(r2.stdout)
            self.assertEqual(s2['triangles'], 4)
            self.assertEqual(out_strip.stat().st_size, 12 * 4)

    def test_farm64_arm64_disasm_cli(self):
        words = [
            0x8b010012,  # add x18, x0, x1
            0x1e212812,  # fadd s18, s0, s1
            0x14000004,  # b +0x10
        ]
        with tempfile.TemporaryDirectory() as td:
            in_bin = Path(td) / 'code.bin'
            in_bin.write_bytes(struct.pack(f'<{len(words)}I', *words))
            r = _fast_run(
                ['arm64-disasm', '--input', str(in_bin), '--base-addr', '4096'],
                capture=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            entries = json.loads(r.stdout)
            self.assertEqual(len(entries), 3)
            self.assertEqual(entries[0]['addr'], 4096)
            self.assertTrue(entries[0]['touches_x18'])
            self.assertFalse(entries[1]['touches_x18'])
            self.assertEqual(entries[2]['branch_target'], 4096 + 8 + 16)

            # 0x-prefixed hex args for --offset, --len, and --base-addr.
            r_hex = _fast_run(
                [
                    'arm64-disasm',
                    '--input', str(in_bin),
                    '--offset', '0x4',
                    '--len', '0x8',
                    '--base-addr', '0x1000',
                ],
                capture=True,
            )
            self.assertEqual(r_hex.returncode, 0, r_hex.stderr)
            hex_entries = json.loads(r_hex.stdout)
            self.assertEqual(len(hex_entries), 2)
            self.assertEqual(hex_entries[0]['addr'], 0x1000)
            self.assertFalse(hex_entries[0]['touches_x18'])
            self.assertEqual(hex_entries[1]['branch_target'], 0x1004 + 16)

    def test_spv_and_mesh_cli_hardening(self):
        def _inst(op: int, *args: int) -> list[int]:
            return [((len(args) + 1) << 16) | op, *args]

        def _str_words(s: str) -> list[int]:
            b = s.encode('utf-8') + b'\x00'
            while len(b) % 4:
                b += b'\x00'
            return list(struct.unpack(f'<{len(b) // 4}I', b))

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            # Truncated OpExtension (wc=100) and zero-word-count SPIR-V must return non-zero exit (not SIGABRT).
            for name, payload in (
                ('trunc_ext.spv', struct.pack('<6I', 0x07230203, 0x00010000, 0, 10, 0, (100 << 16) | 10)),
                ('zero_wc.spv', struct.pack('<6I', 0x07230203, 0x00010000, 0, 10, 0, 0x00000011)),
            ):
                p = root / name
                p.write_bytes(payload)
                r_insp = _fast_run(['spv-inspect', '--input', str(p)], capture=True, check=False)
                self.assertGreater(r_insp.returncode, 0, f'expected clean error (not signal) for {name}')
                r_noop = _fast_run(
                    ['spv-transform', '--input', str(p), '--out', str(root / f'out_{name}')],
                    capture=True,
                    check=False,
                )
                self.assertGreater(r_noop.returncode, 0, f'expected no-op spv-transform to validate {name}')

            # OpGroupDecorate (74) + OpDecorateString (5632) pruning and atomic in-place --input == --out rewrite.
            words = [0x07230203, 0x00010300, 0, 20, 0]
            words += _inst(17, 1)
            words += _inst(17, 61)
            words += _inst(14, 0, 1)
            words += _inst(15, 0, 5, *_str_words('main'), 8)
            words += _inst(73, 18)
            words += _inst(74, 18, 8, 9)
            words += _inst(5632, 8, 5635, *_str_words('sub_id'))
            words += _inst(71, 8, 11, 41)
            words += _inst(19, 1)
            words += _inst(33, 2, 1)
            words += _inst(21, 3, 32, 0)
            words += _inst(32, 4, 1, 3)
            words += _inst(59, 4, 8, 1)
            words += _inst(43, 3, 9, 0)
            words += _inst(54, 1, 5, 0, 2)
            words += _inst(248, 6)
            words += _inst(61, 3, 11, 8)
            words += _inst(253)
            words += _inst(56)
            spv_inplace = root / 'inplace.spv'
            spv_inplace.write_bytes(struct.pack(f'<{len(words)}I', *words))
            r_ip = _fast_run(
                ['spv-transform', '--input', str(spv_inplace), '--out', str(spv_inplace), '--single-lane'],
                capture=True,
                check=False,
            )
            self.assertEqual(r_ip.returncode, 0, r_ip.stderr)
            r_check = _fast_run(['spv-inspect', '--input', str(spv_inplace)], capture=True, check=False)
            self.assertEqual(r_check.returncode, 0, r_check.stderr)
            import dmsh_ios_offline
            _, out_ins = dmsh_ios_offline._spv_parse_words(spv_inplace.read_bytes())
            self.assertFalse(any((x[0] & 0xFFFF) == 5632 and len(x) > 1 and x[1] == 8 for x in out_ins))
            grp_ins = [x for x in out_ins if (x[0] & 0xFFFF) == 74]
            self.assertEqual(len(grp_ins), 1)
            self.assertEqual(grp_ins[0][2:], [9])

            # mesh-opt rejects --u16-indices --unstripify with --restart-index > 0xFFFF and absurd inferred vcount.
            u16_strip = root / 'u16_strip.bin'
            u16_strip.write_bytes(struct.pack('<4H', 0, 1, 2, 3))
            r_bad_rs = _fast_run(
                [
                    'mesh-opt',
                    '--input', str(u16_strip),
                    '--out', str(root / 'u16_out.bin'),
                    '--u16-indices',
                    '--unstripify',
                    '--restart-index', '70000',
                ],
                capture=True,
                check=False,
            )
            self.assertGreater(r_bad_rs.returncode, 0)

            huge_u32 = root / 'huge_u32.bin'
            huge_u32.write_bytes(struct.pack('<3I', 0, 1, 0xFFFFFFFF))
            r_huge = _fast_run(
                ['mesh-opt', '--input', str(huge_u32), '--out', str(root / 'huge_out.bin')],
                capture=True,
                check=False,
            )
            self.assertGreater(r_huge.returncode, 0)


if __name__ == '__main__':
    unittest.main()
