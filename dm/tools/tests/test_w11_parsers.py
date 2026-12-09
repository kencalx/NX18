#!/usr/bin/env python3
"""Wave 11 parser OOM & adversarial boundary regression tests for nso.py, nacp.py, and nro_collect.py."""
import base64
import hashlib
import struct
import sys
import tempfile
import tracemalloc
import types
import unittest
import zlib
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
TOOLS_DIR = Path(__file__).resolve().parents[1]
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))
if str(REPO / 'dm/tools') not in sys.path:
    sys.path.append(str(REPO / 'dm/tools'))

import nacp
import nro_collect
import nso

# Exact 409-byte Atheris crash reproducer (crash-16649ff36c2a43275c7b38a8746cd17d135b029e):
# flags=0x1000ff (NSO_ZSTD + all compressed + all hashes), data.mo=0x5c5c0000, data.sz=0x5c, csz=[0,0,0].
ATHERIS_409B_NSO_ZSTD_OOM = base64.b64decode(
    'TlNPMAAAAAAAAPD//wAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAXFxc'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAP/////////8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAkAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AABcXFwAAAAAAAAAAAAAAAAAAAAAAAAAAAAA//////////wAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAABcAAAAAAAAAAAAAAAA//////////wAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAA=='
)


def _make_nso_header(flags, segs, csz, bss=0, hashes=None):
    hdr = bytearray(0x100)
    hdr[:4] = b'NSO0'
    struct.pack_into('<I', hdr, 0x0C, flags)
    for i, (fo, mo, sz) in enumerate(segs):
        struct.pack_into('<III', hdr, 0x10 + i * 0x10, fo, mo, sz)
    struct.pack_into('<I', hdr, 0x3C, bss)
    hdr[0x40:0x60] = bytes(range(0x20))
    struct.pack_into('<III', hdr, 0x60, *csz)
    if hashes:
        for i, digest in enumerate(hashes):
            hdr[0xA0 + i * 0x20:0xC0 + i * 0x20] = digest
    return hdr


def _make_zbic_frame_header(fcs, fcs_flag=None, single_seg=1, dict_id_flag=0, wd=None):
    if fcs_flag is None:
        if fcs is None:
            fcs_flag, single_seg = 0, 0
        elif fcs < 256:
            fcs_flag, single_seg = 0, 1
        elif fcs < 65536 + 256:
            fcs_flag, single_seg = 1, 1
        elif fcs < (1 << 32):
            fcs_flag, single_seg = 2, 1
        else:
            fcs_flag, single_seg = 3, 1
    fhd = ((fcs_flag & 3) << 6) | ((single_seg & 1) << 5) | (dict_id_flag & 3)
    out = bytearray(b'ZBIC')
    out.append(fhd)
    if not single_seg:
        out.append(0 if wd is None else wd)
    out.extend(b'\x00' * (0, 1, 2, 4)[dict_id_flag])
    if fcs is not None:
        if fcs_flag == 0:
            out.append(fcs)
        elif fcs_flag == 1:
            out.extend(struct.pack('<H', fcs - 256))
        elif fcs_flag == 2:
            out.extend(struct.pack('<I', fcs))
        else:
            out.extend(struct.pack('<Q', fcs))
    return bytes(out)


class TestW11NsoHardening(unittest.TestCase):
    def _assert_refused_low_mem(self, data, *fragments):
        tracemalloc.start()
        try:
            with self.assertRaises(nso.Error) as ctx:
                nso.load(data, 'fuzz_case')
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        msg = str(ctx.exception)
        for frag in fragments:
            self.assertIn(frag, msg)
        self.assertLess(peak, 1 << 20, f'peak allocation too large: {peak:#x}')

    def test_exact_409b_atheris_oom_reproducer(self):
        self.assertEqual(len(ATHERIS_409B_NSO_ZSTD_OOM), 409)
        self.assertEqual(hashlib.sha1(ATHERIS_409B_NSO_ZSTD_OOM).hexdigest(), '16649ff36c2a43275c7b38a8746cd17d135b029e')
        self._assert_refused_low_mem(ATHERIS_409B_NSO_ZSTD_OOM, 'fuzz_case')

    def test_nso_zstd_uncompressed_gap_oom(self):
        # NSO_ZSTD set while flags & 7 == 0 (no compressed segments) must still enforce span check.
        hdr = _make_nso_header(
            nso.NSO_ZSTD,
            [(0x100, 0, 0), (0x100, 0, 0), (0x100, 0x5C5C0000, 0)],
            [0, 0, 0],
        )
        self._assert_refused_low_mem(bytes(hdr), 'span', 'more than a file of')

    def test_nso_zstd_empty_compressed_segments_gap_oom(self):
        # All three segments compressed with sz=0, c=0, plus huge inter-segment zero gap.
        hdr = _make_nso_header(
            nso.NSO_ZSTD | 0x7,
            [(0x100, 0, 0), (0x100, 0, 0), (0x100, 0x5C5C0000, 0)],
            [0, 0, 0],
        )
        self._assert_refused_low_mem(bytes(hdr), 'span', 'more than a file of')

    def test_nso_zstd_zero_stored_nonzero_size(self):
        hdr = _make_nso_header(
            nso.NSO_ZSTD | 0x4,
            [(0x100, 0, 0), (0x100, 0, 0), (0x100, 0, 0x5C)],
            [0, 0, 0],
        )
        self._assert_refused_low_mem(bytes(hdr), 'data segment', 'from 0 stored')

    def test_nso_zstd_huge_segment_no_gap_refused_before_decompress(self):
        # Tiny stored ZBIC payload claiming 80 MiB (no gap) must fail before invoking zbic or bytearray(end).
        payload = _make_zbic_frame_header(0x05000000) + b'\x00' * 16
        hdr = _make_nso_header(
            nso.NSO_ZSTD | 0x1,
            [(0x100, 0, 0x05000000), (0x100, 0x05000000, 0), (0x100, 0x05000000, 0)],
            [len(payload), 0, 0],
        )
        fake_zbic = types.SimpleNamespace(
            decompress=mock.Mock(side_effect=AssertionError('zbic.decompress should not be called'))
        )
        with mock.patch.dict(sys.modules, {'zbic': fake_zbic}):
            self._assert_refused_low_mem(bytes(hdr + payload), 'span', 'ZBIC')
        fake_zbic.decompress.assert_not_called()

    def test_nso_zstd_bad_magic_within_cap_allocates_no_image(self):
        # 8 MiB is under ZSTD_SMALL_CAP, but garbage ZBIC payload must fail BEFORE bytearray(8 MiB).
        payload = b'NOPE' + b'\x00' * 28
        hdr = _make_nso_header(
            nso.NSO_ZSTD | 0x1,
            [(0x100, 0, 0x00800000), (0x100, 0x00800000, 0), (0x100, 0x00800000, 0)],
            [len(payload), 0, 0],
        )
        self._assert_refused_low_mem(bytes(hdr + payload), 'ZBIC')

    def test_nso_zstd_fcs_mismatch_and_huge_window_refused_before_decompress(self):
        fake_zbic = types.SimpleNamespace(
            decompress=mock.Mock(side_effect=AssertionError('zbic.decompress should not be called'))
        )
        cases = [
            (_make_zbic_frame_header(200, fcs_flag=0, single_seg=1), 100),
            (_make_zbic_frame_header(1000, fcs_flag=1, single_seg=1), 500),
            (_make_zbic_frame_header(0x04000000, fcs_flag=2, single_seg=1), 0x1000),
            (_make_zbic_frame_header(1 << 33, fcs_flag=3, single_seg=1), 0x1000),
            (_make_zbic_frame_header(None, fcs_flag=0, single_seg=0, wd=0xF8), 0x1000),
        ]
        with mock.patch.dict(sys.modules, {'zbic': fake_zbic}):
            for zhdr, claimed in cases:
                payload = zhdr + b'\x00' * 8
                hdr = _make_nso_header(
                    nso.NSO_ZSTD | 0x1,
                    [(0x100, 0, claimed), (0x100, (claimed + 0xFFF) & ~0xFFF, 0), (0x100, (claimed + 0xFFF) & ~0xFFF, 0)],
                    [len(payload), 0, 0],
                )
                self._assert_refused_low_mem(bytes(hdr + payload), 'ZBIC')
        fake_zbic.decompress.assert_not_called()

    def test_nso_zstd_valid_mock_roundtrip_and_hash_check(self):
        text = b'\xAA' * 0x1200
        ro = b'\xBB' * 0x400
        data = b'\xCC' * 0x800
        z_text = _make_zbic_frame_header(len(text)) + b'T' * 8
        z_data = _make_zbic_frame_header(len(data)) + b'D' * 8
        body = z_text + ro + z_data
        ro_off = 0x2000
        data_off = 0x3000
        hdr = _make_nso_header(
            nso.NSO_ZSTD | 0x38 | 0x5,
            [(0x100, 0, len(text)), (0x100 + len(z_text), ro_off, len(ro)), (0x100 + len(z_text) + len(ro), data_off, len(data))],
            [len(z_text), len(ro), len(z_data)],
            bss=0x2000,
            hashes=[hashlib.sha256(text).digest(), hashlib.sha256(ro).digest(), hashlib.sha256(data).digest()],
        )
        mapping = {z_text: text, z_data: data}
        fake_zbic = types.SimpleNamespace(decompress=lambda raw: mapping[raw])
        with mock.patch.dict(sys.modules, {'zbic': fake_zbic}):
            mod = nso.load(bytes(hdr + body), 'zbic_ok')
        self.assertEqual(bytes(mod.image[:len(text)]), text)
        self.assertEqual(bytes(mod.image[ro_off:ro_off + len(ro)]), ro)
        self.assertEqual(bytes(mod.image[data_off:data_off + len(data)]), data)
        self.assertEqual(mod.bss, 0x2000)

        # Bad SHA-256 on compressed ZBIC segment must raise nso.Error before returning.
        bad = bytearray(hdr + body)
        bad[0xA0] ^= 0xFF
        with mock.patch.dict(sys.modules, {'zbic': fake_zbic}):
            self._assert_refused_low_mem(bytes(bad), 'SHA-256')

    def test_lz4_zero_stored_and_nro_boundaries(self):
        hdr = _make_nso_header(
            0x1,
            [(0x100, 0, 0x100), (0x100, 0x1000, 0), (0x100, 0x1000, 0)],
            [0, 0, 0],
        )
        self._assert_refused_low_mem(bytes(hdr), 'from 0 stored')

        # Compressed NRO (flag bit 1) rejected cleanly
        nro = bytearray(0x3000)
        nro[0x10:0x14] = b'NRO0'
        struct.pack_into('<II', nro, 0x18, len(nro), nso.NRO_COMPRESSED)
        self._assert_refused_low_mem(bytes(nro), 'compressed NRO')


class TestW11NacpAndNroCollect(unittest.TestCase):
    def test_nacp_deflate_bomb_and_boundaries(self):
        # Craft raw deflate stream expanding to > 0x6000 bytes (1 MiB zeros)
        z = zlib.compressobj(9, zlib.DEFLATED, -15)
        bomb = z.compress(b'\x00' * (1 << 20)) + z.flush()
        payload = struct.pack('<H', len(bomb)) + bomb
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'control.nacp'
            p.write_bytes(payload)
            tracemalloc.start()
            try:
                self.assertEqual(nacp.name(p), '')
                self.assertEqual(nacp.version(p), '')
                self.assertEqual(nacp.languages(p), [])
                self.assertEqual(nacp.ratings(p), {})
                self.assertEqual(nacp.ids(p), (None, None))
                _, peak = tracemalloc.get_traced_memory()
            finally:
                tracemalloc.stop()
            self.assertLess(peak, 1 << 20)

    def test_nrr_hashes_truncated_and_huge_count(self):
        with tempfile.TemporaryDirectory() as tmp:
            nrr_dir = Path(tmp) / '.nrr'
            nrr_dir.mkdir()
            (nrr_dir / 'short.nrr').write_bytes(b'NRR0\x00')
            (nrr_dir / 'short_v1.nrr').write_bytes(b'NRR0\x00\x01' + bytes(0x400))
            huge = bytearray(0x360)
            huge[:4] = b'NRR0'
            struct.pack_into('<II', huge, 0x340, 0x350, 0xFFFFFFFF)
            (nrr_dir / 'huge.nrr').write_bytes(bytes(huge))
            bad_off = bytearray(0x360)
            bad_off[:4] = b'NRR0'
            struct.pack_into('<II', bad_off, 0x340, 0x100000, 10)
            (nrr_dir / 'badoff.nrr').write_bytes(bytes(bad_off))

            hashes = nro_collect.nrr_hashes(tmp)
            self.assertEqual(hashes, {})

    def test_nro_collect_zstd_bomb_bounded(self):
        try:
            zstd = nro_collect.zstd_mod()
        except SystemExit:
            self.skipTest('zstd module unavailable in this Python')
        # Construct a zstd stream starting with an NRO0 header claiming 0x1000 bytes, followed by 8 MiB of zeros.
        fake_nro = bytearray(0x1000)
        fake_nro[0x10:0x14] = b'NRO0'
        struct.pack_into('<I', fake_nro, 0x18, 0x1000)
        bomb = zstd.compress(bytes(fake_nro) + b'\x00' * (8 << 20))
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'bomb.bin'
            p.write_bytes(bomb)
            tracemalloc.start()
            try:
                res = nro_collect.scan((str(p), 0, len(bomb), {b'\x00' * 32}))
                _, peak = tracemalloc.get_traced_memory()
            finally:
                tracemalloc.stop()
            self.assertEqual(res, [])
            self.assertLess(peak, 2 << 20)

    def test_nro_collect_empty_file_scan(self):
        try:
            nro_collect.zstd_mod()
        except SystemExit:
            self.skipTest('zstd module unavailable in this Python')
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / 'empty.bin'
            p.write_bytes(b'')
            self.assertEqual(nro_collect.scan((str(p), 0, 0, {b'\x00' * 32})), [])


if __name__ == '__main__':
    unittest.main()
