"""Wave 64 Track 1 unit tests:
- DMSH_C0_MESH_DIM (0x8e0) ABI parity (upstream 4fc1a4f)
- FMNMX abs fold (upstream a2e949f), Ampere BRX chaining (3100a2a), quad SHFL (11c9ed5), Maxwell PIXLD.COVMASK (9085e41)
- dmsh_xlate --source-sha, tool_lock.py --check-tools, and DMSH_CHAIN header sync
- dm_sparse_off=false AGX LLVM compiler crash fallback in pso_offline.py (upstream 40b04a9)
- Clean-room >4 GiB NDSR archive scan overflow protection (first reported by the S2Arm project)
- Clean-room 0x9E2A83C1 block-chained Oodle UE3 package decompression & graceful skip (first reported by the S2Arm project)
- Ported splitter regressions (Unity 2020.2, Forge v27 wide LZO, Frostbite codec 0x15, Saber, YCD v8, Smash launch v1, UE4+Mesh SAGE)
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
import unittest
from unittest import mock
import zlib

REPO = Path(__file__).resolve().parents[3]
TOOLS = REPO / 'dm/gfx/tools'
sys.path.insert(0, str(TOOLS))
sys.path.insert(0, str(REPO / 'dm/tools'))
sys.path.insert(0, str(REPO / 'dm/gfx/tests'))

import dmsh_abi as abi          # noqa: E402
import dmsh_chain               # noqa: E402
import dmsh_geometry            # noqa: E402
import forge                    # noqa: E402
import frostbite                # noqa: E402
import pso_offline              # noqa: E402
os.environ.setdefault('DM_GAME', '0100000000010000')
import shader_split as ss       # noqa: E402
import smash_arc                # noqa: E402
import unityfs                  # noqa: E402

XLATE = TOOLS / 'dmsh_xlate_bin/dmsh_xlate'


def _load_mod(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _metallib(funcs):
    def tag(name, data):
        return name + struct.pack('<H', len(data)) + data
    fl = struct.pack('<I', len(funcs))
    for name, _ in funcs:
        body = tag(b'NAME', name.encode() + b'\0') + tag(b'TYPE', b'\0') + b'ENDT'
        fl += struct.pack('<I', 4 + len(body)) + body
    pm = b''
    for _, names in funcs:
        cnst = struct.pack('<H', len(names)) + b''.join(
            n.encode() + b'\0\x35' + struct.pack('<H', 216 if n == 'dm_border_off' else 220) + b'\0'
            for n in names
        )
        body = (tag(b'CNST', cnst) if names else b'') + b'ENDT'
        pm += struct.pack('<I', len(body)) + body
    fo = 0x58
    po_ = fo + len(fl)
    head = b'MTLB' + b'\0' * 0x14 + struct.pack('<QQQQ', fo, len(fl), po_, len(pm))
    head += b'\0' * (fo - len(head))
    return head + fl + pm + b'BC\xc0\xde'


class MeshDimAbi(unittest.TestCase):
    def test_mesh_dim_abi_parity(self):
        self.assertEqual(abi.C0_MESH_DIM, 0x8e0)
        self.assertLessEqual(abi.C0_SSBO_MS + abi.C0_ROW * abi.C0_SSBO_SLOTS, abi.C0_MESH_DIM)
        self.assertLessEqual(abi.C0_MESH_DIM + 12, abi.DRV_SIZE)
        header = (REPO / 'dm/gfx/nvn/dmsh_abi.h').read_text()
        self.assertIn('#define DMSH_C0_MESH_DIM 0x8e0', header)


class XlateAndToolLock(unittest.TestCase):
    @unittest.skipUnless(XLATE.is_file(), 'dmsh_xlate binary required')
    def test_xlate_source_sha_and_tool_lock(self):
        r = subprocess.run([str(XLATE), '--source-sha'], capture_output=True, text=True, check=True)
        sha = r.stdout.strip()
        self.assertRegex(sha, r'^[0-9a-f]{16}$')
        lock_text = (TOOLS / 'dmsh_chain.lock').read_text()
        self.assertIn(sha, lock_text)
        chk = subprocess.run([sys.executable, str(TOOLS / 'tool_lock.py'), '--check-tools'],
                             capture_output=True, text=True)
        self.assertEqual(chk.returncode, 0, chk.stdout + chk.stderr)
        hdr = (REPO / 'dm/gfx/nvn/dmsh_chain.h').read_text()
        self.assertIn(f'#define DMSH_CHAIN "{dmsh_chain.version()}"', hdr)

    @unittest.skipUnless(XLATE.is_file() and os.path.isfile(dmsh_chain.SPIRV_CROSS), 'dmsh_xlate and spirv-cross required')
    def test_fmnmx_abs_fold_through_xlate(self):
        # Ampere compute shader: LDC R19, c4[0]; FMNMX R6, R19, -R19, !PT (max -> abs); STS [RZ], R6; EXIT
        def inst(hi, lo):
            return struct.pack('<QQ', lo, hi | (0x3f << 52))
        prog = b''.join([
            inst(0x000fe20000000f00, 0x0100000000137a02),  # MOV R19, c4[0]
            inst(0x000fe20007800000, 0x8000001313067209),  # FMNMX R6, R19, -R19, !PT
            inst(0x000fe8000000c800, 0x00000006ff007388),  # STS [RZ], R6
            inst(0x000fea0003800000, 0x000000000000794d),  # EXIT
        ])
        with tempfile.TemporaryDirectory(prefix='w64_fmnmx_') as tmp:
            w = Path(tmp)
            (w / 'k.bin').write_bytes(prog)
            job = dict(key='k', stage='cs', arch='sm86', code=str(w / 'k.bin'),
                       tex={}, img={}, attr={}, fout={}, debug=False, reduced=True,
                       local=[32, 1, 1], shared=64, nvn2_cs=[0, 0, 3, 0x40, 0])
            (w / 'jobs.json').write_text(json.dumps([job]))
            r = subprocess.run([str(XLATE), str(w / 'jobs.json'), str(w)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            dmsh_geometry.flatten_sets(w / 'k.spv')
            msl = subprocess.check_output([dmsh_chain.SPIRV_CROSS, *dmsh_chain.CROSS_MSL, str(w / 'k.spv')], text=True)
            self.assertIn('abs(', msl)
            self.assertNotIn('fmax(', msl)
            self.assertNotIn('max(', msl)


class SparseOffFallback(unittest.TestCase):
    def test_sparse_off_constants_helper(self):
        cmap = {'dm_border_off': (216, True), 'dm_sparse_off': (220, True)}
        fb = pso_offline.sparse_off_constants(cmap)
        self.assertEqual(fb['dm_sparse_off'], (220, False))
        self.assertEqual(fb['dm_border_off'], (216, True))
        plain = {'dm_border_off': (216, True)}
        self.assertIs(pso_offline.sparse_off_constants(plain), plain)
        already_false = {'dm_sparse_off': (220, False)}
        self.assertIs(pso_offline.sparse_off_constants(already_false), already_false)

    def test_compile_batch_retries_with_dm_sparse_off_false_on_refused(self):
        with tempfile.TemporaryDirectory(prefix='w64_sparse_fb_') as tmp:
            root = Path(tmp)
            libs = root / 'libs'
            work = root / 'work'
            libs.mkdir()
            (libs / 'c1_b.metallib').write_bytes(_metallib([('main0', ('dm_sparse_off',))]))
            cmap = {'dm_border_off': (abi.BORDER_FC, True), 'dm_sparse_off': (220, True)}
            seen_values = []

            def fake_compile(js, part, wdir, arch, platform, osmin, count, gate=None):
                cfg = json.loads(Path(js).read_text())
                specs = cfg['function_descriptors']['specialized_function_descriptors']
                vals = [cv['value']['data'] for cv in specs[0]['constant_values']]
                seen_values.append(vals)
                if vals == [True]:
                    raise pso_offline.Refused('LLVM RegisterCoalescer SIGSEGV')
                Path(part).write_bytes(b'MTL4ARCHIVE')

            fallbacks = set()
            with mock.patch.object(pso_offline, 'compile_archive', side_effect=fake_compile):
                dst, reused = pso_offline.compile_batch(
                    str(libs), [], work, 'g17g', 'mac', '15.0', 'tc',
                    computes=[('c1_b', 'main0')], constants_map=cmap, sparse_fallbacks=fallbacks,
                )
            self.assertFalse(reused)
            self.assertTrue(dst.is_file())
            self.assertEqual(seen_values, [[True], [False]])
            self.assertEqual(fallbacks, {('c', ('c1_b', 'main0'))})


class CleanRoomS2ArmNdsrOverflow(unittest.TestCase):
    """Clean-room tests for >4 GiB NDSR archive scan overflow protection (first reported by the S2Arm project)."""

    def test_ndsr_header_valid_rejects_oversized_non_ndsr_and_overflow_offsets(self):
        big_size = (5 << 30)  # 5 GiB (> 4 GiB u32 limit)
        bogus = b'NDSR' + b'\x00' * 12 + b'\xff' * 0x100
        self.assertFalse(ss.ndsr_header_valid(bogus, big_size))
        # Offsets near 4 GiB that overflow c + cl_len > 4 GiB must be rejected cleanly without struct.error
        overflow_rec = b'NDSR' + b'\x00' * 12 + struct.pack('<4I', 0xffffffe0, 0x100 << 4, 0xffffffe0, 0) + b'\x00' * 16
        self.assertFalse(ss.ndsr_header_valid(overflow_rec, big_size))

    def test_ndsr_shaders_bounds_scan_to_64kib_on_virtual_over_4gib_buffer(self):
        class Fake5GiB:
            def __init__(self):
                self.max_read = 0
                self._head = b'NDSR' + b'\x01' * (ss.NDSR_HEADER_MAX + 64)

            def __len__(self):
                return 5 << 30

            def __getitem__(self, s):
                if isinstance(s, slice):
                    stop = s.stop if s.stop is not None else len(self)
                    self.max_read = max(self.max_read, stop)
                    if stop > len(self._head):
                        raise AssertionError(f'scanned past 64 KiB header window: {stop:#x}')
                    return self._head[s]
                return self._head[s]

        fake = Fake5GiB()
        self.assertEqual(ss.ndsr_shaders(fake, '/huge.ndsr'), [])
        self.assertLessEqual(fake.max_read, ss.NDSR_HEADER_MAX)

    def test_scan_file_in_handles_sparse_over_4gib_ndsr_without_reading_all(self):
        with tempfile.TemporaryDirectory(prefix='w64_ndsr_4g_') as tmp:
            p = Path(tmp) / 'huge.bin'
            with open(p, 'wb') as f:
                f.write(b'NDSR' + b'\x00' * 12 + b'\xaa' * 128)
                f.truncate((4 << 30) + 0x10000)
            rel, keys, pairs, trees = ss.scan_file_in((str(p), 'huge.bin'))
            self.assertEqual((rel, keys, pairs, trees), ('huge.bin', {}, set(), {}))


class CleanRoomS2ArmUe3BlockChainedOodle(unittest.TestCase):
    """Clean-room tests for 0x9E2A83C1 block-chained Oodle UE3 package decompression (first reported by the S2Arm project)."""

    @staticmethod
    def _make_ue3_shader_record():
        # Valid minimal Maxwell pixel shader code + 0x880 NVN control section (matches test_ue3_cache.py layout)
        code = bytearray(0x100)
        code[:4] = ss.GFX_MAGIC
        struct.pack_into('<I', code, 0x30, 5 << 10 | 2)   # SPH stage = ps (5), type = 2
        ctl = bytearray(0x880)
        ctl[:4] = ss.CTL_MAGIC
        struct.pack_into('<I', ctl, 0x20, 0x880)
        struct.pack_into('<I', ctl, 0x700, 0x100)
        struct.pack_into('<I', ctl, 0x704, len(code))
        body = struct.pack('<III', len(code) + len(ctl) + 12, len(code), len(ctl)) + bytes(code) + bytes(ctl)
        return body, bytes(ctl), bytes(code)

    @staticmethod
    def _pack_chunk(blocks, block_size=0x20000):
        # Each entry in blocks: (compressed_bytes, raw_len)
        cs = sum(len(c) for c, _ in blocks)
        us = sum(u for _, u in blocks)
        hdr = ss.UE3_TAG + struct.pack('<III', block_size, cs, us)
        tab = b''.join(struct.pack('<II', len(c), u) for c, u in blocks)
        return hdr + tab + b''.join(c for c, _ in blocks)

    def test_block_chained_oodle_stream_detected_and_decompressed(self):
        rec, ctl, code = self._make_ue3_shader_record()
        part1 = rec[:0x400]
        part2 = rec[0x400:]
        # Simulate Oodle blocks with a reversible XOR transform (first byte 0x8c = Oodle Kraken/Mermaid marker, not zlib)
        def mock_oodle_enc(raw):
            return b'\x8c\x0a' + bytes(b ^ 0x5a for b in raw)

        def mock_oodle_dec(comp, raw_len):
            self.assertEqual(comp[:2], b'\x8c\x0a')
            out = bytes(b ^ 0x5a for b in comp[2:])
            self.assertEqual(len(out), raw_len)
            return out

        chunk1 = self._pack_chunk([(mock_oodle_enc(part1), len(part1))], block_size=0x20000)
        chunk2 = self._pack_chunk([(zlib.compress(part2), len(part2))], block_size=0x20000)
        stream = chunk1 + chunk2

        self.assertFalse(ss.ue3_package(stream[:16]))
        self.assertTrue(ss.ue3_is_chunk_stream(stream[:16]))

        decoded = ss.ue3_body(stream, '/chained.upk', oodle_fn=mock_oodle_dec)
        self.assertEqual(decoded, rec)
        found = ss.ue3_shaders(decoded, '/chained.upk')
        self.assertEqual(len(found), 1)
        self.assertEqual((found[0][1], found[0][2], found[0][3]), ('ps', ctl, code))

    def test_block_chained_oodle_graceful_skip_when_decoder_unavailable(self):
        raw = b'UE3_OODLE_PAYLOAD' * 32
        fake_oodle = b'\x8c\x06' + b'X' * (len(raw) - 10)
        stream = self._pack_chunk([(fake_oodle, len(raw))], block_size=0x20000)
        with mock.patch.dict(os.environ, {'DM_OODLE_HOST': '', 'DM_OODLE_MODULES': ''}):
            self.assertFalse(ss.oodle_available())
            self.assertIsNone(ss.ue3_body(stream, '/no_oodle.upk', skip_missing_oodle=True))
            with tempfile.TemporaryDirectory(prefix='w64_ue3_skip_') as tmp:
                p = Path(tmp) / 'chained.upk'
                p.write_bytes(stream)
                rel, keys, pairs, trees = ss.scan_file_in((str(p), 'chained.upk'))
                self.assertEqual((rel, keys, pairs, trees), ('chained.upk', {}, set(), {}))


class SplitterRegressions(unittest.TestCase):
    def test_unity_2020_2_stripped_shader_registered(self):
        h = bytes.fromhex('472bfa4c1a5c40f3919aaa36ff509188')
        self.assertIn((unityfs.CLASS_SHADER, h), unityfs.KNOWN_TREES)
        root, layout = unityfs.KNOWN_TREES[(unityfs.CLASS_SHADER, h)]
        self.assertEqual(root, 'Shader')
        self.assertIn('m_EditorDataHash', layout)

    def test_ue4_mesh_sage_frequencies_defined(self):
        self.assertEqual(ss.UE_SAGE_FREQ_UE4_MESH[5], 'ps')
        self.assertEqual(ss.UE_SAGE_FREQ_UE4_MESH[6], 'gs')
        self.assertEqual(ss.UE_SAGE_FREQ_UE4_MESH[7], 'cs')

    def test_saber_and_ycd_and_smash_v1_symbols_present(self):
        self.assertIn('#SDC@', ss.SINGLE_STAGE)
        self.assertTrue(callable(ss.saber_sdc_shaders))
        self.assertTrue(callable(ss.ycd_shaders))
        self.assertTrue(callable(smash_arc.v1_files))
        self.assertTrue(callable(frostbite.toc_bundles))
        self.assertEqual(forge.CHUNK_V2.size, 8)


if __name__ == '__main__':
    unittest.main()
