"""Differential Rust vs Python parity and C host romfs_image.h validation tests for romfs_image.subset_image / nx18-fast romfs-subset."""
from pathlib import Path
import os
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/tools'))
import romfs   # noqa: E402
import romfs_image   # noqa: E402

try:
    from compression import zstd as _zstd
except ImportError:
    from backports import zstd as _zstd   # type: ignore[import-not-found]


def _compile_c_validator(build_dir: Path) -> Path:
    """Compile a minimal C harness that calls romfs_image_open() from dm/host/romfs_image.h."""
    src = build_dir / 'check_romfs.c'
    exe = build_dir / 'check_romfs'
    src.write_text(
        '#include <stdio.h>\n'
        '#include "romfs_image.h"\n'
        'int main(int argc, char **argv) {\n'
        '    if (argc != 2) return 2;\n'
        '    romfs_img *m = romfs_image_open(argv[1]);\n'
        '    if (!m) {\n'
        '        fprintf(stderr, "romfs_image_open failed errno=%d\\n", errno);\n'
        '        return 1;\n'
        '    }\n'
        '    printf("ok n=%llu damaged=%llu dict=%llu\\n", (unsigned long long)m->n, (unsigned long long)m->damaged, (unsigned long long)m->dict_size);\n'
        '    romfs_image_close(m);\n'
        '    return 0;\n'
        '}\n',
        encoding='utf-8',
    )
    zstd_dir = REPO / 'dm/third_party/zstd'
    zstd_c = zstd_dir / 'zstddeclib.c'
    cmd = ['clang', '-std=c11', '-O1', '-DDM_ZSTD=1', f'-I{REPO / "dm/host"}', f'-I{zstd_dir}', str(src), str(zstd_c), '-lpthread', '-o', str(exe)]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f'clang failed:\n{r.stderr}')
    return exe


def _build_dmromfs2_fixture(out_path: Path) -> dict[str, bytes]:
    """Create a rich DMROMFS2 image covering raw, DAMAGED|PLAIN_HEAD, ZSTD, ZSTD_DICT, ZSTD_BLK, LZ4_BLK, shared offset, and nested dirs."""
    samples = [f'voice line number {i:04d} repeated phrase for dictionary training!'.encode() * 8 for i in range(64)]
    dict_bytes = _zstd.train_dict(samples, 4096).dict_content
    zdict = _zstd.ZstdDict(dict_bytes)

    raw_keep = b'RAW_KEEP_DATA_' * 200
    raw_drop = b'RAW_DROP_DATA_' * 200
    dict_payload = (b'voice line number 0012 repeated phrase for dictionary training!' * 20)
    zstd_payload = (b'Single frame zstd compressible text! ' * 100)
    zblk_payload = (b'Seekable zstd block payload ABCDEF0123456789 ' * 4000)  # > 128 KiB
    lz4_payload = (b'Seekable lz4 block payload 9876543210FEDCBA ' * 4000)   # > 128 KiB

    # Compress each entry
    c_dict = _zstd.ZstdCompressor(level=3, zstd_dict=zdict).compress(dict_payload, mode=_zstd.ZstdCompressor.FLUSH_FRAME)
    c_zstd = _zstd.ZstdCompressor(level=3).compress(zstd_payload, mode=_zstd.ZstdCompressor.FLUSH_FRAME)

    def make_blk(data: bytes, compress_fn) -> bytes:
        bsz = 65536
        blocks = [data[i:i + bsz] for i in range(0, len(data), bsz)]
        ends = []
        payload = bytearray()
        for blk in blocks:
            is_raw, out = compress_fn(blk)
            payload += out
            ends.append(len(payload) | (romfs_image.IMG_ZBLK_RAW_BIT if is_raw else 0))
        return struct.pack('<II', bsz, len(blocks)) + struct.pack(f'<{len(blocks)}Q', *ends) + bytes(payload)

    c_zblk = make_blk(zblk_payload, lambda b: romfs_image._compress_block((b, 3)))
    c_lz4 = make_blk(lz4_payload, romfs_image._compress_lz4_block)

    # Breadth-first tree:
    # 0: "" (dir, children 1..3: Data, Voice)
    # 1: "Data" (dir, children 3..8: dup_a.bin, dup_b.bin, lz4.bin, plain.bin, zblk.bin, zstd.bin)
    # 2: "Voice" (dir, children 9..11: EUfr, USen)
    # 3: dup_a.bin (raw_keep, shared offset)
    # 4: dup_b.bin (raw_keep, SAME shared offset!)
    # 5: lz4.bin (IMG_ENT_LZ4_BLK)
    # 6: plain.bin (raw_keep, IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD)
    # 7: zblk.bin (IMG_ENT_ZSTD_BLK)
    # 8: zstd.bin (IMG_ENT_ZSTD)
    # 9: EUfr (dir, children 11..12: drop_dict.bars)
    # 10: USen (dir, children 12..13: keep_dict.bars)
    # 11: drop_dict.bars (raw_drop)
    # 12: keep_dict.bars (IMG_ENT_ZSTD_DICT)
    body = bytearray(b'\0' * romfs_image.HEAD2.size)
    def pad16():
        rem = len(body) % 16
        if rem:
            body.extend(b'\0' * (16 - rem))

    pad16()
    dict_off = len(body)
    body.extend(dict_bytes)

    pad16(); off_shared = len(body); body.extend(raw_keep)
    pad16(); off_lz4 = len(body); body.extend(c_lz4)
    pad16(); off_plain = len(body); body.extend(raw_keep)
    pad16(); off_zblk = len(body); body.extend(c_zblk)
    pad16(); off_zstd = len(body); body.extend(struct.pack('<I', len(c_zstd)) + c_zstd)
    pad16(); off_drop = len(body); body.extend(raw_drop)
    pad16(); off_dict_ent = len(body); body.extend(struct.pack('<I', len(c_dict)) + c_dict)

    raw_ents = [
        (b'', 0, 1, 2, 0),
        (b'Data', 0, 3, 6, 0),
        (b'Voice', 0, 9, 2, 0),
        (b'dup_a.bin', 1, off_shared, len(raw_keep), 0),
        (b'dup_b.bin', 1, off_shared, len(raw_keep), 0),
        (b'lz4.bin', 1, off_lz4, len(lz4_payload), romfs_image.IMG_ENT_LZ4_BLK),
        (b'plain.bin', 1, off_plain, len(raw_keep), romfs_image.IMG_ENT_DAMAGED | romfs_image.IMG_ENT_PLAIN_HEAD),
        (b'zblk.bin', 1, off_zblk, len(zblk_payload), romfs_image.IMG_ENT_ZSTD_BLK),
        (b'zstd.bin', 1, off_zstd, len(zstd_payload), romfs_image.IMG_ENT_ZSTD),
        (b'EUfr', 0, 11, 1, 0),
        (b'USen', 0, 12, 1, 0),
        (b'drop_dict.bars', 1, off_drop, len(raw_drop), 0),
        (b'keep_dict.bars', 1, off_dict_ent, len(dict_payload), romfs_image.IMG_ENT_ZSTD_DICT),
    ]
    idx = bytearray()
    pool = bytearray()
    for name, kind, a, b, fl in raw_ents:
        idx += romfs_image.ENT.pack(a, b, len(pool), len(name), kind, fl)
        pool += name
    idx += pool
    idx_off = len(body)
    body.extend(idx)
    body[0:romfs_image.HEAD2.size] = romfs_image.HEAD2.pack(
        romfs_image.MAGIC2, idx_off, len(idx), len(raw_ents), dict_off, len(dict_bytes),
    )
    out_path.write_bytes(bytes(body))
    return {
        'Data/dup_a.bin': raw_keep,
        'Data/dup_b.bin': raw_keep,
        'Data/lz4.bin': lz4_payload,
        'Data/plain.bin': raw_keep,
        'Data/zblk.bin': zblk_payload,
        'Data/zstd.bin': zstd_payload,
        'Voice/EUfr/drop_dict.bars': raw_drop,
        'Voice/USen/keep_dict.bars': dict_payload,
    }


class RomfsSubsetTest(unittest.TestCase):
    def test_emptied_directory_passes_host_and_python_index_validators(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_dir = root / 'romfs'
            files = {
                'Voice/Resource/USen/a.bars': b'USEN' * 2048,
                'Voice/Resource/EUfr/b.bars': b'EUFR' * 4096,
                'Data/keep.bin': b'KEEP' * 1024,
            }
            for rel, data in files.items():
                p = src_dir / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(data)
            src_img = root / 'src.img'
            ents = romfs_image.entries(str(src_dir))
            Path(romfs_image.write(ents, str(src_img), romfs_image.copy_file)).rename(src_img)

            out_rust = root / 'out_rust.img'
            out_py = root / 'out_py.img'
            drop = {'Voice/Resource/EUfr/b.bars'}

            res_rust = romfs_image.subset_image(src_img, drop, out_rust)
            prev = os.environ.get('NX18_NO_RUST')
            os.environ['NX18_NO_RUST'] = '1'
            try:
                res_py = romfs_image.subset_image(src_img, drop, out_py)
            finally:
                if prev is None:
                    os.environ.pop('NX18_NO_RUST', None)
                else:
                    os.environ['NX18_NO_RUST'] = prev

            self.assertEqual(res_rust['dropped_files'], 1)
            self.assertEqual(res_rust['kept_files'], 2)
            self.assertEqual(res_rust, res_py)
            self.assertEqual(out_rust.read_bytes(), out_py.read_bytes())

            # Python validators: EUfr directory still exists (empty), dropped file is gone, kept files match
            idx = romfs_image.read_index(str(out_rust))
            self.assertIn('Voice/Resource/EUfr', idx)
            self.assertTrue(idx['Voice/Resource/EUfr'][0])
            self.assertNotIn('Voice/Resource/EUfr/b.bars', idx)
            img = romfs.Image(str(out_rust))
            with romfs.open(f'{out_rust}/Voice/Resource/USen/a.bars', 'rb') as f:
                self.assertEqual(f.read(), files['Voice/Resource/USen/a.bars'])
            with romfs.open(f'{out_rust}/Data/keep.bin', 'rb') as f:
                self.assertEqual(f.read(), files['Data/keep.bin'])
            eufr_k = img.find('Voice/Resource/EUfr')
            self.assertIsNotNone(eufr_k)
            self.assertEqual(list(img.children(eufr_k)), [])

            # C host validator (dm/host/romfs_image.h)
            c_exe = _compile_c_validator(root)
            r = subprocess.run([str(c_exe), str(out_rust)], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)

    def test_dmromfs2_dict_retained_and_pruned(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_img = root / 'v2.img'
            payloads = _build_dmromfs2_fixture(src_img)
            c_exe = _compile_c_validator(root)

            # Case A: drop raw file in EUfr, KEEP IMG_ENT_ZSTD_DICT entry in USen -> dict preserved
            a_rust = root / 'a_rust.img'
            a_py = root / 'a_py.img'
            res_a = romfs_image.subset_image(src_img, {'Voice/EUfr/drop_dict.bars'}, a_rust)
            prev = os.environ.get('NX18_NO_RUST')
            os.environ['NX18_NO_RUST'] = '1'
            try:
                res_a_py = romfs_image.subset_image(src_img, {'Voice/EUfr/drop_dict.bars'}, a_py)
            finally:
                if prev is None:
                    os.environ.pop('NX18_NO_RUST', None)
                else:
                    os.environ['NX18_NO_RUST'] = prev

            self.assertEqual(res_a, res_a_py)
            self.assertEqual(a_rust.read_bytes(), a_py.read_bytes())
            # Header retains dict_size > 0
            _, _, _, _, doff_a, dsz_a = romfs_image.HEAD2.unpack_from(a_rust.read_bytes(), 0)
            self.assertGreater(dsz_a, 0)
            self.assertGreaterEqual(doff_a, romfs_image.HEAD2.size)
            # Shared offset between dup_a.bin and dup_b.bin stays deduplicated
            idx_a = romfs_image.read_index(str(a_rust))
            self.assertEqual(idx_a['Data/dup_a.bin'][1], idx_a['Data/dup_b.bin'][1])
            self.assertIn('Voice/EUfr', idx_a)
            self.assertNotIn('Voice/EUfr/drop_dict.bars', idx_a)
            # C validator accepts DMROMFS2 with dict + LZ4_BLK + ZSTD_BLK + DAMAGED|PLAIN_HEAD
            ra = subprocess.run([str(c_exe), str(a_rust)], capture_output=True, text=True)
            self.assertEqual(ra.returncode, 0, ra.stderr)
            self.assertIn('damaged=1', ra.stdout)
            self.assertNotIn('dict=0', ra.stdout)
            # Verify kept dict-compressed & raw entries decode back to exact original payloads
            raw_a = a_rust.read_bytes()
            keep_dict_off = idx_a['Voice/USen/keep_dict.bars'][1]
            clen = struct.unpack_from('<I', raw_a, keep_dict_off)[0]
            dict_dec = _zstd.ZstdDecompressor(zstd_dict=_zstd.ZstdDict(raw_a[doff_a:doff_a + dsz_a]))
            self.assertEqual(dict_dec.decompress(raw_a[keep_dict_off + 4:keep_dict_off + 4 + clen]), payloads['Voice/USen/keep_dict.bars'])
            dup_off, dup_sz = idx_a['Data/dup_a.bin'][1], idx_a['Data/dup_a.bin'][2]
            self.assertEqual(raw_a[dup_off:dup_off + dup_sz], payloads['Data/dup_a.bin'])

            # Case B: drop IMG_ENT_ZSTD_DICT entry -> dict_off == 0 and dict_size == 0
            b_rust = root / 'b_rust.img'
            b_py = root / 'b_py.img'
            romfs_image.subset_image(src_img, {'Voice/USen/keep_dict.bars'}, b_rust)
            prev = os.environ.get('NX18_NO_RUST')
            os.environ['NX18_NO_RUST'] = '1'
            try:
                romfs_image.subset_image(src_img, {'Voice/USen/keep_dict.bars'}, b_py)
            finally:
                if prev is None:
                    os.environ.pop('NX18_NO_RUST', None)
                else:
                    os.environ['NX18_NO_RUST'] = prev

            self.assertEqual(b_rust.read_bytes(), b_py.read_bytes())
            _, _, _, _, doff_b, dsz_b = romfs_image.HEAD2.unpack_from(b_rust.read_bytes(), 0)
            self.assertEqual((doff_b, dsz_b), (0, 0))
            rb = subprocess.run([str(c_exe), str(b_rust)], capture_output=True, text=True)
            self.assertEqual(rb.returncode, 0, rb.stderr)
            self.assertIn('dict=0', rb.stdout)

    def test_corrupt_header_rejects_and_cleans_part_files(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_img = root / 'v2.img'
            _build_dmromfs2_fixture(src_img)
            # Corrupt dict_size=0 while dict_off!=0
            bad = bytearray(src_img.read_bytes())
            magic, ioff, isz, count, doff, _dsz = romfs_image.HEAD2.unpack_from(bad, 0)
            romfs_image.HEAD2.pack_into(bad, 0, magic, ioff, isz, count, doff, 0)
            bad_img = root / 'bad_dict.img'
            bad_img.write_bytes(bytes(bad))

            out_rust = root / 'bad_rust.img'
            with self.assertRaises(RuntimeError):
                romfs_image.subset_image(bad_img, {'Voice/EUfr/drop_dict.bars'}, out_rust)
            self.assertFalse(Path(str(out_rust) + '.part').exists())

            out_py = root / 'bad_py.img'
            with self.assertRaises(ValueError):
                romfs_image._subset_image_py(bad_img, {'Voice/EUfr/drop_dict.bars'}, out_py)
            self.assertFalse(Path(str(out_py) + '.part').exists())

    def test_drop_path_with_trailing_space_preserved_by_rust_and_python(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_dir = root / 'src'
            files = {
                'Audio/French/voice.wem ': b'F' * 8192,
                'Audio/English/voice.wem': b'E' * 8192,
            }
            for rel, data in files.items():
                p = src_dir / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_bytes(data)
            src_img = root / 'space.img'
            ents = romfs_image.entries(str(src_dir))
            part = romfs_image.write(ents, str(src_img), romfs_image.copy_file)
            Path(part).rename(src_img)

            out_rust = root / 'space_rust.img'
            out_py = root / 'space_py.img'
            drop = {'Audio/French/voice.wem '}
            res_rust = romfs_image.subset_image(src_img, drop, out_rust)
            res_py = romfs_image._subset_image_py(src_img, drop, out_py)
            self.assertEqual(res_rust['dropped_files'], 1)
            self.assertEqual(res_rust, res_py)
            self.assertEqual(out_rust.read_bytes(), out_py.read_bytes())


if __name__ == '__main__':
    unittest.main()
