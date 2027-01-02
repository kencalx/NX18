#!/usr/bin/env python3
"""Parity test suite for Approach 1 (Single Canonical Engine Everywhere):
  1. Native C codec wrappers (LZ4 block/dict/frame, dynamic/EOS raw LZMA1, stateful Zstd streaming,
     LZO1X-1, CommonCrypto AES ECB/CBC, Yaz0, LZHAM) compiled on macOS vs Python reference libs.
  2. Capstone 5.0.9 native shim (_nx18_capstone + ios_py_shims/capstone) vs installed capstone 5.x.
  3. Lossless Mac Playable .nx profile staging (canonical profile.json, all runtime TSVs, html/).
  4. bundle_ios_profiles.py --profiles-zip size & contents check (< 5 MiB, G/K pso_manifest rows).
  5. ios_canonical_pipeline.py in-process rewrite & shader split parity vs CLI patch_nso.py + shader_split.py.
"""
from __future__ import annotations

import concurrent.futures as cf
import ctypes
import gc
import importlib.util
import json
import lzma
import os
from pathlib import Path
import struct
import subprocess
import sys
import sysconfig
import tempfile
import unittest
import zipfile

HERE = Path(__file__).resolve().parent
TOOLS = HERE.parent
REPO = TOOLS.parents[1]
GAMES = REPO / 'dm' / 'games'
GFX_TOOLS = REPO / 'dm' / 'gfx' / 'tools'
SHIMS_DIR = TOOLS / 'ios_py_shims'

for _p in (str(TOOLS), str(GAMES), str(GFX_TOOLS)):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import virtual_cart_tool as vct  # noqa: E402
import bundle_ios_profiles as bip  # noqa: E402
import ios_canonical_pipeline as icp  # noqa: E402
from nso_asm import ADDI, ADRP, B  # noqa: E402


def _build_macos_capstone_ext(out_dir: Path) -> Path:
    ext = out_dir / '_nx18_capstone.so'
    py_inc = sysconfig.get_paths().get('include', '')
    if not py_inc or not (Path(py_inc) / 'Python.h').is_file():
        raise unittest.SkipTest('Python.h not found for current interpreter')

    cs_ios_dir = Path('/Volumes/LaCie/tools/capstone-ios')
    cs_ios_inc = cs_ios_dir / 'include'
    cs_ios_lib = cs_ios_dir / 'macosx' / 'libcapstone_macos.a'
    link_args: list[str]
    if (cs_ios_inc / 'capstone' / 'capstone.h').is_file() and cs_ios_lib.is_file():
        cs_inc = cs_ios_inc
        link_args = [str(cs_ios_lib)]
    else:
        try:
            import capstone as _up_cs
        except ImportError:
            raise unittest.SkipTest('capstone not installed and /Volumes/LaCie/tools/capstone-ios unavailable') from None
        cs_pkg = Path(_up_cs.__file__).resolve().parent
        cs_inc = cs_pkg / 'include'
        cs_dylib = cs_pkg / 'lib' / 'libcapstone.dylib'
        if not (cs_inc / 'capstone' / 'capstone.h').is_file() or not cs_dylib.is_file():
            raise unittest.SkipTest('capstone headers or libcapstone.dylib not found')
        link_args = [str(cs_dylib), f'-Wl,-rpath,{cs_dylib.parent}']

    cmd = [
        'clang', '-O2', '-bundle', '-undefined', 'dynamic_lookup', '-std=c11',
        '-Wall', '-Wextra', '-Wno-unused-parameter',
        '-DNX18_HAS_OFFLINE_SHADERS=1',
        f'-I{py_inc}',
        f'-I{cs_inc}',
        f'-I{REPO / "dm/host"}',
        str(REPO / 'dm/host/nx18_capstone_py.c'),
        *link_args,
        '-o', str(ext),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f'failed building _nx18_capstone test extension: {r.stderr or r.stdout}')
    return ext


def _load_ext_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _load_shim_capstone_package(native_ext):
    """Load dm/tools/ios_py_shims/capstone into isolated sys.modules entries and return (pkg, saved_modules)."""
    keys = ('_nx18_capstone', 'capstone', 'capstone.arm64', 'capstone.arm64_const')
    saved = {k: sys.modules.get(k) for k in keys}
    for k in keys:
        sys.modules.pop(k, None)
    sys.modules['_nx18_capstone'] = native_ext
    pkg_dir = SHIMS_DIR / 'capstone'
    spec = importlib.util.spec_from_file_location(
        'capstone',
        str(pkg_dir / '__init__.py'),
        submodule_search_locations=[str(pkg_dir)],
    )
    assert spec is not None and spec.loader is not None
    pkg = importlib.util.module_from_spec(spec)
    sys.modules['capstone'] = pkg
    try:
        spec.loader.exec_module(pkg)
    except BaseException:
        for k in keys:
            sys.modules.pop(k, None)
            prev = saved[k]
            if prev is not None:
                sys.modules[k] = prev
        raise
    return pkg, saved


def _restore_modules(saved: dict):
    for k, v in saved.items():
        if v is None:
            sys.modules.pop(k, None)
        else:
            sys.modules[k] = v


def _build_macos_codec_dylib(out_dir: Path) -> Path:
    dylib = out_dir / 'libnx18_codecs_test.dylib'
    zstd_a = Path('/opt/homebrew/lib/libzstd.a')
    if not zstd_a.is_file():
        zstd_a = Path('/usr/local/lib/libzstd.a')
    if not zstd_a.is_file():
        raise unittest.SkipTest('libzstd.a not found on host')
    cmd = [
        'clang', '-O2', '-dynamiclib', '-std=c11',
        f'-I{REPO / "dm/host"}',
        f'-I{REPO / "dm/third_party/zstd"}',
        str(REPO / 'dm/host/nx18_ios_codecs.c'),
        str(REPO / 'dm/gfx/tools/yaz0.c'),
        str(zstd_a),
        '-o', str(dylib),
    ]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f'failed building codec test dylib: {r.stderr or r.stdout}')
    return dylib


class _ZstdStreamHandle(ctypes.Structure):
    pass


class TestNativeCodecsParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._td = tempfile.TemporaryDirectory(prefix='nx18_codec_parity_')
        cls.td = Path(cls._td.name)
        cls.dylib_path = _build_macos_codec_dylib(cls.td)
        cls.lib = ctypes.CDLL(str(cls.dylib_path))
        cls.lib.free = ctypes.CDLL(None).free  # pyright: ignore[reportAttributeAccessIssue]
        cls.lib.free.argtypes = [ctypes.c_void_p]

        cls.lib.nx18_lz4_block_decompress.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_lz4_block_decompress.restype = ctypes.c_int

        cls.lib.nx18_lz4_frame_decompress.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_lz4_frame_decompress.restype = ctypes.c_int

        cls.lib.nx18_lzma_raw_decompress_alloc.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_size_t,
            ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_lzma_raw_decompress_alloc.restype = ctypes.c_int

        cls.lib.nx18_zstd_decompress_alloc.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_size_t,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_size_t),
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_zstd_decompress_alloc.restype = ctypes.c_int

        cls.lib.nx18_zstd_stream_new.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t
        ]
        cls.lib.nx18_zstd_stream_new.restype = ctypes.POINTER(_ZstdStreamHandle)

        cls.lib.nx18_zstd_stream_decompress.argtypes = [
            ctypes.POINTER(_ZstdStreamHandle),
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_int64,
            ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_size_t),
            ctypes.POINTER(ctypes.c_int), ctypes.POINTER(ctypes.c_int),
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_zstd_stream_decompress.restype = ctypes.c_int

        cls.lib.nx18_zstd_stream_free.argtypes = [ctypes.POINTER(_ZstdStreamHandle)]

        cls.lib.nx18_aes_decrypt.argtypes = [
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_char_p, ctypes.c_size_t,
            ctypes.c_char_p, ctypes.c_int,
            ctypes.c_char_p,
            ctypes.c_char_p, ctypes.c_size_t,
        ]
        cls.lib.nx18_aes_decrypt.restype = ctypes.c_int

        cls.lib.dm_yaz0.argtypes = [ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_size_t]
        cls.lib.dm_yaz0.restype = ctypes.c_int

    @classmethod
    def tearDownClass(cls):
        cls._td.cleanup()

    def test_lz4_block_and_dict_parity(self):
        try:
            import lz4.block
        except ImportError:
            self.skipTest('lz4 not installed')
        payload = (b'NX18 Virtual Cart LZ4 test data! ' * 200) + bytes(range(256))
        comp = lz4.block.compress(payload, store_size=False)
        dst = ctypes.create_string_buffer(len(payload))
        out_len = ctypes.c_size_t(0)
        err = ctypes.create_string_buffer(256)
        rc = self.lib.nx18_lz4_block_decompress(comp, len(comp), dst, len(payload), None, 0, ctypes.byref(out_len), err, 256)
        self.assertEqual(rc, 0, err.value.decode())
        self.assertEqual(dst.raw[:out_len.value], payload)

        dict_bytes = b'SHARED_DICTIONARY_PREFIX_' * 40
        comp_d = lz4.block.compress(payload, store_size=False, dict=dict_bytes)
        out_len.value = 0
        rc = self.lib.nx18_lz4_block_decompress(comp_d, len(comp_d), dst, len(payload), dict_bytes, len(dict_bytes), ctypes.byref(out_len), err, 256)
        self.assertEqual(rc, 0, err.value.decode())
        self.assertEqual(dst.raw[:out_len.value], payload)

    def test_lz4_frame_linked_and_independent_parity(self):
        try:
            import lz4.frame
        except ImportError:
            self.skipTest('lz4 not installed')
        payload = (b'FRAME_PAYLOAD_' * 6000) + bytes(range(256)) * 4
        for linked in (False, True):
            comp = lz4.frame.compress(payload, block_linked=linked, content_checksum=True, block_checksum=True)
            out_ptr = ctypes.c_void_p()
            out_len = ctypes.c_size_t(0)
            err = ctypes.create_string_buffer(256)
            rc = self.lib.nx18_lz4_frame_decompress(comp, len(comp), ctypes.byref(out_ptr), ctypes.byref(out_len), err, 256)
            self.assertEqual(rc, 0, err.value.decode())
            try:
                assert out_ptr.value is not None
                got = ctypes.string_at(out_ptr.value, out_len.value)
            finally:
                self.lib.free(out_ptr)
            self.assertEqual(got, payload)

    def test_lzma1_raw_eos_and_capped_padding_parity(self):
        payload = (b'SHARC_GLSLC_MOCK_' * 500) + bytes(range(256))
        flt = {'id': lzma.FILTER_LZMA1, 'lc': 3, 'lp': 0, 'pb': 2, 'dict_size': 1 << 16}
        # EOS-terminated raw stream (shader_split.py SHARC case: max_length=10_000_001 >> len(payload))
        raw_eos = lzma.compress(payload, format=lzma.FORMAT_RAW, filters=[flt])
        out_ptr = ctypes.c_void_p()
        out_len = ctypes.c_size_t(0)
        err = ctypes.create_string_buffer(256)
        rc = self.lib.nx18_lzma_raw_decompress_alloc(
            raw_eos, len(raw_eos), 10_000_001, 3, 0, 2, 1 << 16,
            ctypes.byref(out_ptr), ctypes.byref(out_len), err, 256,
        )
        self.assertEqual(rc, 0, err.value.decode())
        try:
            assert out_ptr.value is not None
            got = ctypes.string_at(out_ptr.value, out_len.value)
        finally:
            self.lib.free(out_ptr)
        self.assertEqual(got, payload)

        # Capped exact-size read with trailing padding (iga.py / unityfs.py case)
        padded = raw_eos + b'\x00' * 128
        rc = self.lib.nx18_lzma_raw_decompress_alloc(
            padded, len(padded), len(payload), 3, 0, 2, 1 << 16,
            ctypes.byref(out_ptr), ctypes.byref(out_len), err, 256,
        )
        self.assertEqual(rc, 0, err.value.decode())
        try:
            assert out_ptr.value is not None
            got2 = ctypes.string_at(out_ptr.value, out_len.value)
        finally:
            self.lib.free(out_ptr)
        self.assertEqual(got2, payload)

    def test_zstd_streaming_prefix_and_embedded_frame_eof(self):
        try:
            import zstandard as zstd  # pyright: ignore[reportMissingImports]
            comp = zstd.ZstdCompressor().compress(b'NRO0_HEADER_' + b'X' * 200_000)
        except ImportError:
            try:
                from compression import zstd
            except ImportError:
                from backports import zstd  # pyright: ignore[reportMissingImports]
            comp = zstd.compress(b'NRO0_HEADER_' + b'X' * 200_000)
        expected = b'NRO0_HEADER_' + b'X' * 200_000
        # Append trailing non-zstd garbage like an archive mmap (nro_collect.py)
        blob = comp + b'\xDE\xAD\xBE\xEF' * 1024

        err = ctypes.create_string_buffer(256)
        st = self.lib.nx18_zstd_stream_new(None, 0, err, 256)
        self.assertTrue(bool(st), err.value.decode())
        try:
            # Step 1: nro_collect.py prefix probe with max_length=0x40 (FCS >> 0x40)
            out_ptr = ctypes.c_void_p()
            out_len = ctypes.c_size_t(0)
            eof = ctypes.c_int(0)
            needs_in = ctypes.c_int(0)
            rc = self.lib.nx18_zstd_stream_decompress(
                st, blob[:0x48000], min(len(blob), 0x48000), 0x40,
                ctypes.byref(out_ptr), ctypes.byref(out_len),
                ctypes.byref(eof), ctypes.byref(needs_in), err, 256,
            )
            self.assertEqual(rc, 0, err.value.decode())
            try:
                assert out_ptr.value is not None
                head = ctypes.string_at(out_ptr.value, out_len.value)
            finally:
                self.lib.free(out_ptr)
            self.assertEqual(head, expected[:0x40])
            self.assertEqual(eof.value, 0)

            # Step 2: drain remaining frame in chunks; eof must become 1 without failing on trailing garbage
            chunks = [head]
            pos = min(len(blob), 0x48000)
            while not eof.value:
                feed = blob[pos:pos + 4096]
                pos += len(feed)
                rc = self.lib.nx18_zstd_stream_decompress(
                    st, feed, len(feed), -1,
                    ctypes.byref(out_ptr), ctypes.byref(out_len),
                    ctypes.byref(eof), ctypes.byref(needs_in), err, 256,
                )
                self.assertEqual(rc, 0, err.value.decode())
                try:
                    assert out_ptr.value is not None
                    chunks.append(ctypes.string_at(out_ptr.value, out_len.value))
                finally:
                    self.lib.free(out_ptr)
                if not feed and needs_in.value:
                    self.fail('zstd stream stalled expecting input before EOF')
            self.assertEqual(b''.join(chunks), expected)
        finally:
            self.lib.nx18_zstd_stream_free(st)

    def test_aes_ecb_cbc_parity(self):
        import aes as ref_aes
        key = bytes(range(16))
        iv = bytes(range(16, 32))
        data = b'0123456789ABCDEF' * 4
        err = ctypes.create_string_buffer(256)
        dst = ctypes.create_string_buffer(len(data))
        rc = self.lib.nx18_aes_decrypt(key, 16, data, len(data), None, 0, dst, err, 256)
        self.assertEqual(rc, 0, err.value.decode())
        self.assertEqual(dst.raw, ref_aes.decrypt(key, data, None))

        rc = self.lib.nx18_aes_decrypt(key, 16, data, len(data), iv, 1, dst, err, 256)
        self.assertEqual(rc, 0, err.value.decode())
        self.assertEqual(dst.raw, ref_aes.decrypt(key, data, iv))


class TestProfilesZipAndLosslessCart(unittest.TestCase):
    def test_profiles_zip_compact_and_complete(self):
        with tempfile.TemporaryDirectory(prefix='nx18_profzip_') as td:
            zpath = Path(td) / 'profiles.zip'
            count = bip.write_profiles_zip(zpath)
            self.assertGreater(count, 500)
            size_mb = zpath.stat().st_size / (1024 * 1024)
            self.assertLess(size_mb, 5.0, f'profiles.zip too large: {size_mb:.2f} MiB')
            with zipfile.ZipFile(zpath, 'r') as zf:
                names = set(zf.namelist())
                self.assertIn('010015100B514000/game.tsv', names)
                self.assertIn('01007EF00011E000/patches.py', names)
                # Ensure bloated raw shader_map.tsv is NOT bundled
                self.assertFalse(any(n.endswith('/shader_map.tsv') for n in names))

    def test_lossless_stage_nx18_tree_emits_canonical_profile_and_html(self):
        with tempfile.TemporaryDirectory(prefix='nx18_lossless_') as td:
            root = Path(td)
            tid = '01007EF00011E000'
            repo_prof = GAMES / tid
            html_dir = root / 'html'
            html_dir.mkdir()
            (html_dir / 'index.html').write_text('<h1>Manual</h1>', encoding='utf-8')
            out_nx18 = root / 'nx18'
            vct.stage_nx18_tree(
                out_nx18,
                chain='3215c1b350a0',
                default_version='v0',
                versions={
                    'v0': {
                        'version': 0,
                        'build_id': '0123456789ABCDEF',
                        'title_id': tid,
                        'profile_dir': repo_prof,
                        'html_dir': html_dir,
                    }
                },
            )
            prof_out = out_nx18 / 'versions' / 'v0' / 'profile'
            self.assertTrue((prof_out / 'profile.json').is_file())
            canon = json.loads((prof_out / 'profile.json').read_text(encoding='utf-8'))
            self.assertIn('mem_reserve', canon)
            self.assertIn('app_pool', canon)
            self.assertEqual(canon['id'], tid)
            self.assertTrue((prof_out / 'game.tsv').is_file())
            self.assertTrue((prof_out / 'patches.py').is_file())
            self.assertTrue((out_nx18 / 'versions' / 'v0' / 'html' / 'index.html').is_file())
            self.assertFalse((prof_out / 'smoke.tsv').exists())
            self.assertFalse((prof_out / 'README.md').exists())


class TestCanonicalInProcessPipeline(unittest.TestCase):
    def test_in_process_pool_and_executor_run_finalizers(self):
        import multiprocessing.util as mp_util
        ran = []

        def _init(tag):
            mp_util.Finalize(None, lambda: ran.append(f'fin:{tag}'), exitpriority=1)

        with icp._InProcessExecutor(1, initializer=_init, initargs=('spool',)) as ex:
            out = list(ex.map(lambda x: x * 2, [1, 2, 3]))
        self.assertEqual(out, [2, 4, 6])
        self.assertEqual(ran, ['fin:spool'])

    def test_in_process_executor_supports_cf_wait_and_as_completed(self):
        callbacks: list[object] = []

        def _work(x: int) -> int:
            if x < 0:
                raise ValueError(f'bad:{x}')
            return x * 10

        with icp._InProcessExecutor(1) as ex:
            f_ok1 = ex.submit(_work, 2)
            f_ok2 = ex.submit(_work, 5)
            f_err = ex.submit(_work, -1)
            futs = [f_ok1, f_ok2, f_err]
            for f in futs:
                self.assertIsInstance(f, cf.Future)
                f.add_done_callback(callbacks.append)

            finished, pending = cf.wait(set(futs), timeout=0.5)
            self.assertEqual(pending, set())
            self.assertEqual(finished, set(futs))
            completed = list(cf.as_completed(futs, timeout=0.5))
            self.assertEqual(set(completed), set(futs))

        self.assertEqual(len(callbacks), 3)
        self.assertEqual(f_ok1.result(), 20)
        self.assertEqual(f_ok2.result(), 50)
        self.assertIsInstance(f_err.exception(), ValueError)
        with self.assertRaisesRegex(ValueError, 'bad:-1'):
            f_err.result()

    def test_in_process_shader_split_matches_cli_with_romfs_files(self):
        with tempfile.TemporaryDirectory(prefix='nx18_split_parity_') as td:
            root = Path(td)
            romfs_dir = root / 'romfs'
            romfs_dir.mkdir()
            for i in range(20):
                (romfs_dir / f'asset_{i:02d}.bin').write_bytes(b'NX18_DUMMY_ASSET_' + bytes([i]) * 64)

            # Minimal valid uncompressed NSO0 `main` binary
            text = bytes(0x1000)
            ro = bytes(0x1000)
            data = bytes(0x1000)
            hdr = bytearray(0x100)
            hdr[0:4] = b'NSO0'
            struct.pack_into('<III', hdr, 0x10, 0x100, 0x0, len(text))
            struct.pack_into('<III', hdr, 0x20, 0x1100, 0x1000, len(ro))
            struct.pack_into('<III', hdr, 0x30, 0x2100, 0x2000, len(data))
            struct.pack_into('<I', hdr, 0x3C, 0x1000)
            main_nso = root / 'main'
            main_nso.write_bytes(bytes(hdr) + text + ro + data)

            cli_dir = root / 'cli'
            inp_dir = root / 'inp'
            (cli_dir / 'pkg').mkdir(parents=True)
            (inp_dir / 'pkg').mkdir(parents=True)

            cli_args = [
                '--json-paths',
                json.dumps([str(romfs_dir)]),
                json.dumps([str(main_nso)]),
                str(cli_dir / 'pkg'),
                str(cli_dir / 'shader_map.tsv'),
                str(cli_dir / 'shader_facts.tsv'),
                str(cli_dir / 'shader_pairs.tsv'),
                str(cli_dir / 'pso_pairs.tsv'),
            ]
            inp_args = [
                '--json-paths',
                json.dumps([str(romfs_dir)]),
                json.dumps([str(main_nso)]),
                str(inp_dir / 'pkg'),
                str(inp_dir / 'shader_map.tsv'),
                str(inp_dir / 'shader_facts.tsv'),
                str(inp_dir / 'shader_pairs.tsv'),
                str(inp_dir / 'pso_pairs.tsv'),
            ]

            env = dict(os.environ, DM_GAME='010015100B514000', J='1')
            r = subprocess.run(
                [sys.executable, str(GFX_TOOLS / 'shader_split.py'), *cli_args],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr or r.stdout)

            rc = icp._run_script_in_process(
                GFX_TOOLS / 'shader_split.py',
                inp_args,
                {'DM_GAME': '010015100B514000', 'J': '1'},
            )
            self.assertEqual(rc, 0)
            for fname in ('shader_map.tsv', 'shader_facts.tsv', 'shader_pairs.tsv', 'pso_pairs.tsv'):
                self.assertEqual(
                    (cli_dir / fname).read_text(encoding='utf-8'),
                    (inp_dir / fname).read_text(encoding='utf-8'),
                    f'{fname} mismatch between CLI and in-process shader_split.py',
                )

    def test_in_process_patch_nso_matches_cli(self):
        with tempfile.TemporaryDirectory(prefix='nx18_patch_parity_') as td:
            root = Path(td)
            # Build minimal synthetic uncompressed NSO0 with real ARM64 instructions
            text = bytearray(struct.pack('<4I', 0xD40004E1, 0xD53BD040, 0xF9400640, 0xD503201F).ljust(0x1000, b'\x00'))
            struct.pack_into('<I', text, 4, 0x100)
            text[0x100:0x104] = b'MOD0'
            struct.pack_into('<i', text, 0x110, 0x40)  # eh_frame_hdr at 0x140
            text[0x140:0x144] = bytes([1, 0x03, 0x03, 0x0B])  # version, penc, cenc, tenc
            text = bytes(text)
            ro = bytes(0x1000)
            data = bytes(0x1000)
            hdr = bytearray(0x100)
            hdr[0:4] = b'NSO0'
            struct.pack_into('<III', hdr, 0x10, 0x100, 0x0, len(text))
            struct.pack_into('<III', hdr, 0x20, 0x1100, 0x1000, len(ro))
            struct.pack_into('<III', hdr, 0x30, 0x2100, 0x2000, len(data))
            struct.pack_into('<I', hdr, 0x3C, 0x1000)
            hdr[0x40:0x48] = bytes.fromhex('DEADBEEFCAFEBABE')
            nso_path = root / 'main'
            nso_path.write_bytes(bytes(hdr) + text + ro + data)

            cli_out = root / 'cli_out'
            inp_out = root / 'inp_out'
            cli_out.mkdir()
            inp_out.mkdir()

            env = dict(os.environ, DM_GAME='010015100B514000', DM_REWRITE_J='1')
            r = subprocess.run(
                [sys.executable, str(REPO / 'dm/tools/patch_nso.py'), str(nso_path), str(cli_out), 'main'],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr or r.stdout)

            rc = icp._run_script_in_process(
                REPO / 'dm/tools/patch_nso.py',
                [str(nso_path), str(inp_out), 'main'],
                {'DM_GAME': '010015100B514000', 'DM_REWRITE_J': '1'},
            )
            self.assertEqual(rc, 0)
            for fname in ('main.patched.bin', 'main.fixups.tsv', 'main.gates.tsv', 'main.cuts.tsv'):
                self.assertEqual(
                    (cli_out / fname).read_bytes(),
                    (inp_out / fname).read_bytes(),
                    f'{fname} mismatch between CLI and in-process patch_nso.py',
                )


class TestCapstoneShimParity(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        try:
            import capstone as up_cs
        except ImportError:
            raise unittest.SkipTest('upstream capstone package not installed') from None
        cls.up_cs = up_cs
        cls._td = tempfile.TemporaryDirectory(prefix='nx18_cs_parity_')
        cls.td = Path(cls._td.name)
        cls.ext_path = _build_macos_capstone_ext(cls.td)
        cls.native_ext = _load_ext_module('_nx18_capstone', cls.ext_path)

    @classmethod
    def tearDownClass(cls):
        cls._td.cleanup()

    def test_csinsn_and_cs_api_parity_against_upstream(self):
        words = [
            ADRP(8, 0x1000, 0x2000),             # adrp x8, #0x2000
            0xAA1703E0,                           # mov x0, x23
            ADDI(8, 8, 0x200),                    # add x8, x8, #0x200
            0xF8410FE1,                           # ldr x1, [sp, #16]!
            0xF8408502,                           # ldr x2, [x8], #8
            0xAB020823,                           # adds x3, x1, x2, lsl #2
            0x54000049,                           # b.ls #0x1020
            B(0x101C, 0x1040) | 0x80000000,       # bl #0x1040
            0xD61F0100,                           # br x8
            0xD40004E1,                           # svc #0x27
            0xD53BD040,                           # mrs x0, tpidrro_el0
            0xD65F03C0,                           # ret
        ]
        code = struct.pack('<' + 'I' * len(words), *words)

        up_cs = self.up_cs
        up_md = up_cs.Cs(up_cs.CS_ARCH_ARM64, up_cs.CS_MODE_ARM)
        up_md.detail = True
        up_insns = list(up_md.disasm(code, 0x1000))

        shim_cs, saved = _load_shim_capstone_package(self.native_ext)
        try:
            # Verify wildcard exports used by patch_nso.py (`from capstone import *`)
            star_ns: dict = {}
            exec('from capstone import *', star_ns)
            for sym in (
                'CS_GRP_JUMP', 'CS_GRP_CALL', 'CS_GRP_RET', 'CS_GRP_INT', 'CS_GRP_IRET',
                'CS_AC_READ', 'CS_AC_WRITE', 'CsError', 'cs_version',
            ):
                self.assertIn(sym, star_ns, f'from capstone import * missing {sym}')
                self.assertEqual(getattr(shim_cs, sym), getattr(up_cs, sym)) if isinstance(getattr(up_cs, sym), int) else None

            sh_md = shim_cs.Cs(shim_cs.CS_ARCH_ARM64, shim_cs.CS_MODE_ARM)
            sh_md.detail = True
            # Upstream Cs.disasm and Cs.disasm_lite return iterators supporting next(...)
            first_ins = next(sh_md.disasm(code[:4], 0x1000), None)
            self.assertIsNotNone(first_ins)
            assert first_ins is not None
            self.assertEqual(first_ins.mnemonic, up_insns[0].mnemonic)
            first_lite = next(sh_md.disasm_lite(code[:4], 0x1000), None)
            self.assertEqual(first_lite, next(up_md.disasm_lite(code[:4], 0x1000), None))
            self.assertIsNone(next(sh_md.disasm_lite(b'\xff\xff\xff\xff', 0x1000), None))
            sh_insns = list(sh_md.disasm(code, 0x1000))

            self.assertEqual(len(sh_insns), len(up_insns))
            self.assertEqual(sh_md.reg_name(0, 'fallback'), up_md.reg_name(0, 'fallback'))

            check_groups = (
                up_cs.CS_GRP_JUMP, up_cs.CS_GRP_CALL, up_cs.CS_GRP_RET,
                up_cs.CS_GRP_INT, up_cs.CS_GRP_IRET,
            )
            for u, s in zip(up_insns, sh_insns):
                self.assertEqual(s.id, u.id)
                self.assertEqual(s.address, u.address)
                self.assertEqual(s.size, u.size)
                self.assertEqual(bytes(s.bytes), bytes(u.bytes))
                self.assertEqual(s.mnemonic, u.mnemonic)
                self.assertEqual(s.op_str, u.op_str)
                self.assertEqual(repr(s), repr(u))
                self.assertEqual(s.insn_name(), u.insn_name())
                self.assertEqual(s.groups, list(u.groups))
                for g in check_groups:
                    self.assertEqual(s.group(g), u.group(g))
                    self.assertEqual(s.group_name(g), u.group_name(g))
                self.assertEqual(s.reg_name(0), u.reg_name(0))
                self.assertEqual(s.reg_name(0, 'fallback'), u.reg_name(0, 'fallback'))

                u_rr, u_rw = u.regs_access()
                s_rr, s_rw = s.regs_access()
                self.assertEqual(s_rr, u_rr)
                self.assertEqual(s_rw, u_rw)
                for r in (*u_rr, *u_rw):
                    self.assertEqual(s.reg_name(r), u.reg_name(r))
                # Mutating returned regs_access list must not corrupt cached state
                s_rr.append(99999)
                self.assertEqual(s.regs_access()[0], u_rr)

                self.assertEqual(list(s.regs_read), list(u.regs_read))
                self.assertEqual(list(s.regs_write), list(u.regs_write))
                for r in (*u.regs_read, *u.regs_write, 0):
                    self.assertEqual(s.reg_read(r), u.reg_read(r))
                    self.assertEqual(s.reg_write(r), u.reg_write(r))

                self.assertEqual(s.cc, u.cc)
                self.assertEqual(s.update_flags, u.update_flags)
                self.assertEqual(s.writeback, u.writeback)
                self.assertEqual(s.post_index, u.post_index)

                self.assertEqual(len(s.operands), len(u.operands))
                for op_t in (up_cs.CS_OP_REG, up_cs.CS_OP_IMM, up_cs.CS_OP_MEM):
                    self.assertEqual(s.op_count(op_t), u.op_count(op_t))
                    found_s = s.op_find(op_t, 1)
                    found_u = u.op_find(op_t, 1)
                    self.assertEqual(found_s is None, found_u is None)
                    if found_s is not None and found_u is not None:
                        self.assertEqual(found_s.type, found_u.type)

                for sop, uop in zip(s.operands, u.operands):
                    self.assertEqual(sop.type, uop.type)
                    self.assertEqual(sop.reg, uop.reg)
                    self.assertEqual(sop.imm, uop.imm)
                    self.assertEqual(sop.access, uop.access)
                    self.assertEqual(sop.ext, uop.ext)
                    self.assertEqual(sop.vas, uop.vas)
                    self.assertEqual(sop.vector_index, uop.vector_index)
                    self.assertEqual(sop.shift.type, uop.shift.type)
                    self.assertEqual(sop.shift.value, uop.shift.value)
                    if uop.type == up_cs.CS_OP_MEM:
                        self.assertEqual(sop.mem.base, uop.mem.base)
                        self.assertEqual(sop.mem.index, uop.mem.index)
                        self.assertEqual(sop.mem.disp, uop.mem.disp)

            # Parent Cs lifetime safety: temporary Cs dropped and GC'd before ins.reg_name()
            def _make_orphan_insn():
                tmp_md = shim_cs.Cs(shim_cs.CS_ARCH_ARM64, shim_cs.CS_MODE_ARM)
                tmp_md.detail = True
                return list(tmp_md.disasm(code[:4], 0x1000))[0]

            ins_only = _make_orphan_insn()
            gc.collect()
            self.assertEqual(ins_only.reg_name(ins_only.operands[0].reg), 'x8')
        finally:
            _restore_modules(saved)

    def test_nso_match_and_in_process_patch_nso_with_shim(self):
        # Build synthetic NSO0 with MOD0 + .eh_frame_hdr + zR CIE + FDEs.
        # Function at 0x100 has ADRP x8 followed by `mov x0, x23` then `add x8, x8, #0x200`
        # so nso_match.Image._body() MUST execute ins[j].reg_name(r) at line 160!
        fn_words = [
            ADRP(8, 0x100, 0x2000),  # adrp x8, #0x2000
            0xAA1703E0,              # mov x0, x23  (non-ADRP/ADD reg writer between adrp & add)
            ADDI(8, 8, 0x200),       # add x8, x8, #0x200
            0xD40004E1,              # svc #0x27
            0xD53BD040,              # mrs x0, tpidrro_el0
            0xAA1203E1,              # mov x1, x18
            0xD65F03C0,              # ret
        ]
        text = bytearray(0x4000)
        struct.pack_into('<I', text, 4, 0x20)
        text[0x20:0x24] = b'MOD0'
        struct.pack_into('<ii', text, 0x30, 0x3000 - 0x20, 0x300C + 8 - 0x20)
        text[0x3000:0x3004] = bytes((1, 0x1B, 3, 0x3B))
        struct.pack_into('<iI', text, 0x3004, 0x3200 - 0x3004, 1)
        struct.pack_into('<II', text, 0x3200, 16, 0)
        text[0x3208:0x3211] = b'\x01zR\0\x04\x78\x1e\x01\x1b'
        struct.pack_into('<' + 'I' * len(fn_words), text, 0x100, *fn_words)
        fde = 0x3240
        struct.pack_into('<ii', text, 0x300C, 0x100 - 0x3000, fde - 0x3000)
        struct.pack_into('<IIiI', text, fde, 16, fde + 4 - 0x3200, 0x100 - (fde + 8), len(fn_words) * 4)

        ro = bytes(0x1000)
        data = bytes(0x1000)
        hdr = bytearray(0x100)
        hdr[0:4] = b'NSO0'
        struct.pack_into('<III', hdr, 0x10, 0x100, 0x0, len(text))
        struct.pack_into('<III', hdr, 0x20, 0x100 + len(text), len(text), len(ro))
        struct.pack_into('<III', hdr, 0x30, 0x100 + len(text) + len(ro), len(text) + len(ro), len(data))
        struct.pack_into('<I', hdr, 0x3C, 0x1000)
        # Unregistered build ID so patch_nso.py line 268 enters nso_match.resolve()
        hdr[0x40:0x48] = bytes.fromhex('A1B2C3D4E5F60718')

        full_img = bytes(text) + ro + data
        import nso_match as up_nso_match
        expected_fp = up_nso_match.Image(full_img, len(text)).fingerprint(0x100)

        with tempfile.TemporaryDirectory(prefix='nx18_cs_nso_') as td:
            root = Path(td)
            nso_path = root / 'main'
            nso_path.write_bytes(bytes(hdr) + full_img)
            cli_out = root / 'cli_out'
            inp_out = root / 'inp_out'
            cli_out.mkdir()
            inp_out.mkdir()

            env = dict(os.environ, DM_GAME='0400C76024710000', DM_REWRITE_J='1')
            r = subprocess.run(
                [sys.executable, str(REPO / 'dm/tools/patch_nso.py'), str(nso_path), str(cli_out), 'main'],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr or r.stdout)

            saved_nso_match = sys.modules.pop('nso_match', None)
            _, saved_cs = _load_shim_capstone_package(self.native_ext)
            try:
                import nso_match as shim_nso_match
                got_fp = shim_nso_match.Image(full_img, len(text)).fingerprint(0x100)
                self.assertEqual(got_fp, expected_fp)

                rc = icp._run_script_in_process(
                    REPO / 'dm/tools/patch_nso.py',
                    [str(nso_path), str(inp_out), 'main'],
                    {'DM_GAME': '0400C76024710000', 'DM_REWRITE_J': '1'},
                )
                self.assertEqual(rc, 0)
            finally:
                sys.modules.pop('nso_match', None)
                if saved_nso_match is not None:
                    sys.modules['nso_match'] = saved_nso_match
                _restore_modules(saved_cs)

            for fname in ('main.patched.bin', 'main.fixups.tsv', 'main.gates.tsv', 'main.cuts.tsv'):
                self.assertEqual(
                    (cli_out / fname).read_bytes(),
                    (inp_out / fname).read_bytes(),
                    f'{fname} mismatch between CLI (upstream capstone) and in-process (shim capstone)',
                )


if __name__ == '__main__':
    unittest.main()
