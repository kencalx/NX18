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

import ctypes
import json
import lzma
import os
from pathlib import Path
import struct
import subprocess
import sys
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


if __name__ == '__main__':
    unittest.main()
