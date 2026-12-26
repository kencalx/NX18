"""Wave 10-8 regression tests for shader_split, uepak, unityfs, cra, shader_cache, romfs, and romfs_image."""
import io
import os
import struct
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

TOOLS = Path(__file__).resolve().parents[1]
REPO = TOOLS.parents[1]
GFX_TOOLS = REPO / 'dm' / 'gfx' / 'tools'
GAMES = REPO / 'dm' / 'games'
for p in (str(GAMES), str(GFX_TOOLS), str(TOOLS)):
    if p not in sys.path:
        sys.path.insert(0, p)

os.environ.setdefault('DM_GAME', '0100000000010000')
os.environ.setdefault('DM_YAZ0_NATIVE', '0')

import cra  # noqa: E402
import romfs  # noqa: E402
import romfs_image  # noqa: E402
import shader_cache  # noqa: E402
import shader_split as ss  # noqa: E402
import uepak  # noqa: E402
import unityfs  # noqa: E402


class RomfsAndImageHardening(unittest.TestCase):
    def test_read_index_rejects_cycles_huge_alloc_and_traversal(self):
        with tempfile.TemporaryDirectory() as td:
            # 1. Self-loop cyclic root directory (was infinite loop!)
            p = os.path.join(td, 'cyc.img')
            ent = romfs_image.ENT.pack(0, 1, 0, 0, 0, 0)
            hdr = romfs_image.HEAD.pack(romfs_image.MAGIC, 32, len(ent), 1)
            Path(p).write_bytes(hdr + ent)
            with self.assertRaises(ValueError):
                romfs_image.read_index(p)

            # 2. Huge index / entry count
            p2 = os.path.join(td, 'huge.img')
            Path(p2).write_bytes(romfs_image.HEAD.pack(romfs_image.MAGIC, 32, 0x7FFFFFFF, 0x1000000) + b'\x00' * 32)
            with self.assertRaises(ValueError):
                romfs_image.read_index(p2)

            # 3. Path traversal name ("..") or backslash in entry
            for bad_name in (b'..', b'a\\b', b'a/b', b'a\x00b'):
                p3 = os.path.join(td, 'trav.img')
                e0 = romfs_image.ENT.pack(1, 1, 0, 0, 0, 0)
                e1 = romfs_image.ENT.pack(32, 0, 0, len(bad_name), 1, 0)
                idx = e0 + e1 + bad_name
                Path(p3).write_bytes(romfs_image.HEAD.pack(romfs_image.MAGIC, 32, len(idx), 2) + idx)
                with self.assertRaises(ValueError):
                    romfs_image.read_index(p3)
                with self.assertRaises(ValueError):
                    romfs.Image(p3)

    def test_romfs_empty_file_mmap_and_deep_iterative_walk(self):
        with tempfile.TemporaryDirectory() as td:
            # Empty file at 64 KiB granularity-aligned offset
            p = os.path.join(td, 'RomFS.img')
            pad = b'\x00' * (65536 - 32)
            e0 = romfs.ENT.pack(1, 1, 0, 0, 0, 0)
            e1 = romfs.ENT.pack(65536, 0, 0, 5, 1, 0)
            idx = e0 + e1 + b'empty'
            Path(p).write_bytes(romfs.HEAD.pack(romfs.MAGIC, 65536, len(idx), 2) + pad + idx)
            with romfs.open(os.path.join(p, 'empty'), 'rb', buffering=0) as f:
                with romfs.mmap.mmap(f.fileno(), 0, access=romfs.mmap.ACCESS_READ) as m:
                    self.assertEqual(len(m), 0)
                    self.assertEqual(m.read(), b'')
                    self.assertEqual(m.find(b'x'), -1)

            # Deep directory chain (>1100 levels) walked without RecursionError
            depth = 1100
            ents = []
            pool = bytearray()
            for k in range(depth):
                nm = b'' if k == 0 else b'd'
                ents.append(romfs.ENT.pack(k + 1, 1 if k + 1 < depth else 0, len(pool), len(nm), 0, 0))
                pool += nm
            raw_idx = b''.join(ents) + bytes(pool)
            p_deep = os.path.join(td, 'deep.img')
            Path(p_deep).write_bytes(romfs.HEAD.pack(romfs.MAGIC, 32, len(raw_idx), depth) + raw_idx)
            visited = sum(1 for _ in romfs.walk(p_deep))
            self.assertEqual(visited, depth)


class ShaderCacheHardening(unittest.TestCase):
    def test_corrupt_take_and_nonbytes_payload_and_adopted_name(self):
        with tempfile.TemporaryDirectory() as td:
            p1 = os.path.join(td, 'a.db')
            p2 = os.path.join(td, 'corrupt.db')
            Path(p2).write_bytes(b'NOT A SQLITE DATABASE' * 16)
            said = []
            s = shader_cache.Store(p1, say=said.append)
            try:
                with self.assertRaises(shader_cache._SourceDamaged):
                    s.take(p2, 'metallib/')
                ro = shader_cache._ReadOnly([p2], said.append)
                ro.close()
                self.assertTrue(any('[RED]' in line for line in said))
                # Non-bytes payload in blob triggers damage reset instead of TypeError crash
                s.db.execute("INSERT INTO blob(id, hash, codec, payload) VALUES(1, X'01', 0, 12345)")
                s.db.execute("INSERT INTO entry(name, blob, mtime) VALUES('metallib/mac/x.metallib', 1, 0)")
                self.assertIsNone(s.get('metallib/mac/x.metallib'))
                self.assertEqual(s.resets, 1)
            finally:
                s.close()
        self.assertEqual(shader_cache._adopted_name(r'metallib\mac\ab\deadbeef.metallib'), 'metallib/mac/deadbeef.metallib')
        self.assertIsNone(shader_cache._adopted_name('metallib/../ab/deadbeef.metallib'))


class CraHardening(unittest.TestCase):
    def test_cyclic_prefix_and_bombs_and_path_traversal(self):
        # Index.name cycle / zero back
        obj = object.__new__(cra.Index)
        obj.table, obj.count, obj.sums, obj.names = 0, 1, 0, None
        buf = bytearray(64)
        struct.pack_into('<h', buf, 0, 0)
        struct.pack_into('<HBb', buf, 2, 0, 1, -1)
        obj.d = bytes(buf)
        with self.assertRaises(cra.Error):
            obj.name(0)

        # Index2021.name OOB / non-decreasing need
        obj2 = object.__new__(cra.Index2021)
        obj2.table, obj2.count = 8, 2
        buf2 = bytearray(128)
        struct.pack_into('<ii', buf2, 8, -16, -48)
        struct.pack_into('<HB', buf2, 56, 1, 5)
        struct.pack_into('<HB', buf2, 24, 1, 5)
        obj2.d = bytes(buf2)
        with self.assertRaises(cra.Error):
            obj2.name(1)

        # LZ bomb (>4 MiB from tiny input)
        payload = bytearray(b'\x60\x00\x00\x00\x00' + b'A' * 8)
        tok = bytes([0x11, 0x00, 0xFF, 0xFF])
        payload += (b'\x01' + tok * 8) * 100
        with self.assertRaises(cra.Error):
            cra.undo(bytes(payload))

        # Zlib bomb (100 MiB zeros -> > MAX_UNDO 64 MiB)
        comp = zlib.compress(b'\x00' * (70 << 20), 9)
        with self.assertRaises(cra.Error):
            cra.undo(b'\x00' * 16 + comp)

        # Path traversal guard
        with tempfile.TemporaryDirectory() as td:
            for bad in ('../escape', '/etc/passwd', 'a/../../b', 'x\x00y', 'C:/win'):
                with self.assertRaises(cra.Error):
                    cra._safe_extract_path(td, bad)
            ok = cra._safe_extract_path(td, 'shader/font/a.bin')
            self.assertTrue(ok.endswith(os.path.join('shader', 'font', 'a.bin')))


class UepakHardening(unittest.TestCase):
    def test_toc_cycles_bombs_and_posix_names(self):
        # Cyclic file linked list in Toc.names()
        t = object.__new__(uepak.Toc)
        t.path = 'bad.utoc'
        di = struct.pack('<i', 0) + struct.pack('<i4I', 1, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0)
        di += struct.pack('<i3I', 1, 0, 0, 0) + struct.pack('<ii2s', 1, 2, b'a\0')
        t.dir_index = di
        with self.assertRaises(ValueError):
            t.names()

        # Valid dir_index with ../../../ mount point returns clean POSIX relative path
        t2 = object.__new__(uepak.Toc)
        t2.path = 'ok.utoc'
        mount = b'../../../\0'
        di2 = struct.pack('<i', len(mount)) + mount
        di2 += struct.pack('<i4I', 1, 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0)
        di2 += struct.pack('<i3I', 1, 0, 0xFFFFFFFF, 0)
        di2 += struct.pack('<ii12s', 1, 12, b'Game/M.uexp\0')
        t2.dir_index = di2
        self.assertEqual(t2.names(), {0: 'Game/M.uexp'})

        with tempfile.TemporaryDirectory() as td:
            # Huge partition count capped cleanly
            p = os.path.join(td, 'bomb.utoc')
            hdr = bytearray(144)
            hdr[:16] = uepak.TOC_MAGIC
            hdr[16] = 4
            struct.pack_into('<9I', hdr, 20, 144, 0, 0, 12, 0, 32, 65536, 0, 0x08000000)
            Path(p).write_bytes(hdr)
            self.assertEqual(len(uepak.toc_ucas_paths(p)), 1)
            with self.assertRaises(ValueError):
                uepak.Toc(p)

            # Huge entry count rejected before allocating
            p2 = os.path.join(td, 'huge.utoc')
            hdr2 = bytearray(144)
            hdr2[:16] = uepak.TOC_MAGIC
            hdr2[16] = 4
            struct.pack_into('<9I', hdr2, 20, 144, 0x04000000, 0, 12, 0, 32, 65536, 0, 1)
            Path(p2).write_bytes(hdr2)
            with self.assertRaises(ValueError):
                uepak.Toc(p2)

            # Zero block_size rejected
            p3 = os.path.join(td, 'zero_bs.utoc')
            hdr3 = bytearray(144)
            hdr3[:16] = uepak.TOC_MAGIC
            hdr3[16] = 4
            struct.pack_into('<9I', hdr3, 20, 144, 0, 0, 12, 0, 32, 0, 0, 1)
            Path(p3).write_bytes(hdr3)
            with self.assertRaises(ValueError):
                uepak.Toc(p3)


class UnityFSHardening(unittest.TestCase):
    def test_lz4_lzma_bombs_and_negative_lengths(self):
        # LZ4 1 GB bomb from 16 bytes
        hdr = bytearray(b'UnityFS\0') + struct.pack('>I', 6) + b'5.x.x\0' + b'2022.3\0'
        hdr += struct.pack('>qIII', 100, 16, 0x40000000, 2) + b'\x00' * 32
        with self.assertRaises(ValueError):
            unityfs.bundle_files(bytes(hdr))

        # Invalid LZMA properties byte (>= 225)
        with self.assertRaises(ValueError):
            unityfs._decomp(bytes([250, 0, 16, 0, 0, 0]), 64, 1)

        # Negative string length in Reader._read must raise ValueError instead of seeking backwards
        n = unityfs.Node('Base', 'Base', -1, 0)
        n.kids = [unityfs.Node('string', 'a', -1, 0), unityfs.Node('int', 'b', 4, 0)]
        r = unityfs.Reader(struct.pack('<ii', -4, 42), True)
        with self.assertRaises(ValueError):
            unityfs._read(r, n)

        # Truncated serialized file / subprogram raise ValueError cleanly
        with self.assertRaises(ValueError):
            unityfs._tables(b'\x00' * 20, {}, None, None)
        with self.assertRaises(ValueError):
            unityfs.subprogram(b'\x00' * 8)


class ShaderSplitHardening(unittest.TestCase):
    def test_zstd_frame_len_truncated_no_hang(self):
        with self.assertRaises(SystemExit):
            ss.nlg4_unzs(bytes.fromhex('28b52ffd100000'))
        with self.assertRaises(SystemExit):
            ss.zstd_frame_len(b'\x28\xb5\x2f\xfd', 0)

    def test_idrk_snvn_bea_zero_stride_no_hang(self):
        # IDRK zero stride terminates cleanly
        d_idrk = b'IDRK0000' + struct.pack('<QQ', 0, 0) + b'\x00' * 64
        self.assertEqual(list(ss.idrk_entries(d_idrk)), [])

        # SNVN zero control length fails closed instead of looping forever
        ctl = bytearray(0x880)
        ctl[0:4] = ss.CTL_MAGIC
        struct.pack_into('<I', ctl, 0x20, 0)
        comp = zlib.compress(bytes(ctl))
        body = b'\x00' * 16 + struct.pack('>IIBI', 0, 0x880, 0, len(comp)) + comp
        with self.assertRaises(SystemExit):
            ss.snvn_records(body, 0, len(body), 'test', '>')

        # BEA huge count / zero size fails closed
        d_bea = bytearray(0x100)
        d_bea[0:4] = b'SCNE'
        struct.pack_into('<QQ', d_bea, 0x20, 10_000_000, 0x40)
        d_bea[0x40:0x44] = b'ASST'
        with self.assertRaises(SystemExit):
            list(ss.bea_members(bytes(d_bea), 'test'))

    def test_gfpak_pacx4_xnb_undcx_bombs_and_heaps_nan(self):
        # GFPAK LZ4 bomb
        d_gf = bytearray(0x60)
        d_gf[0:12] = b'GFLXPACK\x00\x10\x00\x00'
        struct.pack_into('<IIQ', d_gf, 0x10, 1, 0, 0x30)
        struct.pack_into('<2xHII4xQ', d_gf, 0x30, 2, 0x40000000, 8, 0x50)
        with self.assertRaises(SystemExit):
            list(ss.gfpak_members(bytes(d_gf), 'test'))

        # PACx4 LZ4 bomb
        with self.assertRaises(SystemExit):
            ss.pacx4_unchunk(b'\x00' * 16, 0, [(8, 0x40000000)], 0x40000000, 'test')

        # XNB LZ4 bomb raises LzxError cleanly
        xnb = bytearray(b'XNBw\x05\x40') + struct.pack('<II', 24, 0x40000000) + b'\x00' * 10
        with self.assertRaises(ss.LzxError):
            ss.xnb_decompress(bytes(xnb))

        # Truncated DCX / BND3 / PGDAT / unsized / RFRM fail closed
        with self.assertRaises(SystemExit):
            ss.undcx(b'DCX\x00' + b'\x00' * 8, 'test')
        with self.assertRaises(SystemExit):
            list(ss.bnd3_members(b'BND3' + b'\x00' * 8, 'test'))
        self.assertIsNone(ss.pgdat_members(b'DAT\x00' + b'\x00' * 4, 'test'))
        self.assertEqual(ss.unsized(b'', 'test'), b'')

        # Heaps PAK with float NaN returns None instead of unhandled ValueError
        buf = bytearray(b'PAK\x00')
        body = bytearray(b'\x01a\x02') + struct.pack('<diI', float('nan'), 4, 0) + b'DATA'
        buf += struct.pack('<ii', 12 + len(body), 4) + body
        self.assertIsNone(ss.heaps_pak_files(io.BytesIO(bytes(buf))))


if __name__ == '__main__':
    unittest.main()
