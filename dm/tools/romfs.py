"""Read-only paths inside DMROMFS1 / DMROMFS2 / DMROMFSN images, without extracting their contents.

Readers opt into Path/open/os/mmap here; the real filesystem is untouched. A path
like /game/RomFS.img/Data/archive is a bounded view of that image entry. Ordinary
paths retain their normal behavior, including writes to generated outputs.
"""
from __future__ import annotations

import builtins
from contextlib import contextmanager, ExitStack
from contextvars import ContextVar
import errno
import fnmatch
import functools
import hashlib
import io
import mmap as _mmap
import os as _os
from pathlib import Path as _Path
import stat as _stat
import struct
import sys
from types import SimpleNamespace
from typing import TYPE_CHECKING

HEAD = struct.Struct('<8sQQQ')
HEAD2 = struct.Struct('<8sQQQQQ')
HEAD4 = struct.Struct('<8sQQQQQIIIIQQQ32sII')
HEAD4_SIZE = 512
ENT = struct.Struct('<QQIHBB')
NX_BLK = struct.Struct('<QIIBBHI')
MAGIC = b'DMROMFS1'
MAGIC2 = b'DMROMFS2'
MAGIC4 = b'DMROMFSN'
IMG_ENT_DAMAGED = 0x01
IMG_ENT_ZSTD = 0x10
IMG_ENT_ZSTD_DICT = 0x20
IMG_ENT_ZSTD_BLK = 0x40
IMG_ENT_PLAIN_HEAD = 0x80
IMG_ENT_COMP_MASK = IMG_ENT_ZSTD | IMG_ENT_ZSTD_DICT | IMG_ENT_ZSTD_BLK
IMG_ZBLK_RAW_BIT = 1 << 63
ZDICT_MAX = 4 << 20
ZBLK_MIN = 4096
ZBLK_MAX = 1 << 20
NX_STORED_MAX = ZBLK_MAX + 65536
NX_CHECK_SIZE = 16384
NX_DATA_START = 8192
NX_PAGE_SIZE = 4096
NX_FLAG_VERIFY_CRC = 1
NX18_MAGIC = b'N18C'
NXAR_MAGIC = b'NXAR'
NX18_SEAL_TAG = b'NX18S001'
NX18_SEAL_CRC_XOR = 0x4E583138
NX18_CART_SEAL_DOMAIN = b'NX18-EXCLUSIVE-VIRTUAL-CART-V01!'

_CRC32C_TABLES = None
_AES_MOD = None


def _nx18_ctr_crypt_offset(key, iv_prefix, byte_offset, data):
    if not data:
        return b''
    native = sys.modules.get('_nx18_native')
    if native is not None and hasattr(native, 'aes_ctr_crypt_offset'):
        return native.aes_ctr_crypt_offset(key, iv_prefix, int(byte_offset), data)
    global _AES_MOD
    if _AES_MOD is None:
        try:
            import aes as _aes_mod
            _AES_MOD = _aes_mod
        except ImportError as err:
            import importlib.util
            aes_path = _os.path.join(_os.path.dirname(_os.path.abspath(__file__)), 'aes.py')
            spec = importlib.util.spec_from_file_location('aes', aes_path)
            if spec is None or spec.loader is None:
                raise RuntimeError('unable to load aes.py for N18C Virtual Cart unsealing') from err
            mod = importlib.util.module_from_spec(spec)
            spec.loader.exec_module(mod)
            _AES_MOD = mod
    return _AES_MOD.ctr_crypt_offset(key, iv_prefix, byte_offset, data)


def _crc32c(data):
    global _CRC32C_TABLES
    if _CRC32C_TABLES is None:
        t0 = []
        for i in range(256):
            c = i
            for _ in range(8):
                c = (c >> 1) ^ (0x82F63B78 if c & 1 else 0)
            t0.append(c)
        ts = [t0]
        for _ in range(7):
            ts.append([(c >> 8) ^ t0[c & 0xFF] for c in ts[-1]])
        _CRC32C_TABLES = ts
    t0, t1, t2, t3, t4, t5, t6, t7 = _CRC32C_TABLES
    c = 0xFFFFFFFF
    mv = memoryview(data).cast('B')
    n = len(mv) & ~7
    for (q,) in struct.iter_unpack('<Q', mv[:n]):
        q ^= c
        c = (t7[q & 0xFF] ^ t6[(q >> 8) & 0xFF] ^ t5[(q >> 16) & 0xFF] ^ t4[(q >> 24) & 0xFF] ^
             t3[(q >> 32) & 0xFF] ^ t2[(q >> 40) & 0xFF] ^ t1[(q >> 48) & 0xFF] ^ t0[q >> 56])
    for x in mv[n:]:
        c = (c >> 8) ^ t0[(c ^ x) & 0xFF]
    return c ^ 0xFFFFFFFF


def _zstd():
    try:
        from compression import zstd
        return zstd
    except ImportError:
        try:
            from backports import zstd   # type: ignore[import-not-found]
            return zstd
        except ImportError:
            return None


class Image:
    def __init__(self, path):
        self.path = _os.path.abspath(path)
        self.stat = _os.stat(self.path)
        self.nx_path = None
        self.nx_blocks = ()
        self.nx_refs = ()
        self.nx_checks = ()
        self.nx_flags = 0
        self.nx_verify_crc = False
        self.nx_generation = 0
        self.nx_data_end = 0
        self._nx_seal = None
        self._nx_seal_loaded = False
        with builtins.open(self.path, 'rb') as f:
            head = f.read(HEAD.size)
            if len(head) < HEAD.size: raise ValueError(f'invalid RomFS image header: {path}')
            magic, off, size, count = HEAD.unpack(head)
            if magic == MAGIC:
                self.version, hdr_sz, self.dict_off, self.dict_size = 1, HEAD.size, 0, 0
            elif magic == MAGIC2:
                extra = f.read(HEAD2.size - HEAD.size)
                if len(extra) < HEAD2.size - HEAD.size: raise ValueError(f'invalid RomFS image header: {path}')
                self.version, hdr_sz = 2, HEAD2.size
                self.dict_off, self.dict_size = struct.unpack('<QQ', extra)
            elif magic == MAGIC4:
                rest = f.read(HEAD4_SIZE - HEAD.size)
                if len(rest) < HEAD4_SIZE - HEAD.size: raise ValueError(f'invalid RomFS image header: {path}')
                head4 = head + rest
                (_, off, size, count, nx_gen, nx_data_end, nx_block_count, nx_ref_count,
                 nx_check_count, nx_path_len, nx_blocks_off, nx_refs_off, nx_checks_off,
                 _snap_id, nx_flags, nx_reserved0) = HEAD4.unpack_from(head4, 0)
                self.version, hdr_sz, self.dict_off, self.dict_size = 4, HEAD4_SIZE, 0, 0
                if nx_data_end < NX_DATA_START or nx_data_end > (1 << 63) - 1:
                    raise ValueError(f'invalid DMROMFSN data_end: {path}')
                if (nx_flags & ~NX_FLAG_VERIFY_CRC) or nx_reserved0 != 0:
                    raise ValueError(f'invalid DMROMFSN flags or reserved field: {path}')
                if not 1 <= nx_path_len <= 383:
                    raise ValueError(f'invalid DMROMFSN path length: {path}')
                nx_path_raw = head4[128:128 + nx_path_len]
                if b'\0' in nx_path_raw or any(head4[128 + nx_path_len:]):
                    raise ValueError(f'invalid DMROMFSN path field: {path}')
                try:
                    nx_path_str = nx_path_raw.decode('utf-8')
                except UnicodeDecodeError as error:
                    raise ValueError(f'invalid DMROMFSN UTF-8 path: {path}') from error
                if nx_block_count == 0 and (nx_ref_count != 0 or nx_check_count != 0):
                    raise ValueError(f'invalid DMROMFSN empty block tables: {path}')
                if (nx_flags & NX_FLAG_VERIFY_CRC) and nx_block_count > 0 and nx_check_count == 0:
                    raise ValueError(f'invalid DMROMFSN CRC flag without checks: {path}')
                if not 0 < count <= 0xffffffff or off < hdr_sz or (off & 15) or off > self.stat.st_size or size != self.stat.st_size - off or count > size // ENT.size:
                    raise ValueError(f'invalid RomFS image header: {path}')
                cur = HEAD4_SIZE
                if nx_block_count:
                    bsz = nx_block_count * NX_BLK.size
                    if (nx_blocks_off & 15) or nx_blocks_off < cur or nx_blocks_off > self.stat.st_size or bsz > self.stat.st_size - nx_blocks_off:
                        raise ValueError(f'invalid DMROMFSN block table bounds: {path}')
                    cur = nx_blocks_off + bsz
                elif nx_blocks_off != 0:
                    raise ValueError(f'invalid DMROMFSN block table offset: {path}')
                if nx_ref_count:
                    rsz = nx_ref_count * 4
                    if (nx_refs_off & 15) or nx_refs_off < cur or nx_refs_off > self.stat.st_size or rsz > self.stat.st_size - nx_refs_off:
                        raise ValueError(f'invalid DMROMFSN ref table bounds: {path}')
                    cur = nx_refs_off + rsz
                elif nx_refs_off != 0:
                    raise ValueError(f'invalid DMROMFSN ref table offset: {path}')
                if nx_check_count:
                    csz = nx_check_count * 4
                    if (nx_checks_off & 15) or nx_checks_off < cur or nx_checks_off > self.stat.st_size or csz > self.stat.st_size - nx_checks_off:
                        raise ValueError(f'invalid DMROMFSN check table bounds: {path}')
                    cur = nx_checks_off + csz
                elif nx_checks_off != 0:
                    raise ValueError(f'invalid DMROMFSN check table offset: {path}')
                if off < cur:
                    raise ValueError(f'overlapping DMROMFSN tables: {path}')
                if nx_block_count:
                    f.seek(nx_blocks_off)
                    braw = f.read(nx_block_count * NX_BLK.size)
                    if len(braw) != nx_block_count * NX_BLK.size:
                        raise ValueError(f'incomplete DMROMFSN block table: {path}')
                    self.nx_blocks = tuple(NX_BLK.unpack_from(braw, i * NX_BLK.size) for i in range(nx_block_count))
                if nx_ref_count:
                    f.seek(nx_refs_off)
                    rraw = f.read(nx_ref_count * 4)
                    if len(rraw) != nx_ref_count * 4:
                        raise ValueError(f'incomplete DMROMFSN ref table: {path}')
                    self.nx_refs = struct.unpack(f'<{nx_ref_count}I', rraw)
                if nx_check_count:
                    f.seek(nx_checks_off)
                    craw = f.read(nx_check_count * 4)
                    if len(craw) != nx_check_count * 4:
                        raise ValueError(f'incomplete DMROMFSN check table: {path}')
                    self.nx_checks = struct.unpack(f'<{nx_check_count}I', craw)
                for data_off, stored, logical, codec, bflags, r0, first_check in self.nx_blocks:
                    if (data_off < NX_DATA_START or (data_off & 15) or data_off > nx_data_end or
                        stored < 1 or stored > NX_STORED_MAX or stored > nx_data_end - data_off or
                        logical < 1 or logical > ZBLK_MAX or codec > 1 or bflags != 0 or r0 != 0):
                        raise ValueError(f'invalid DMROMFSN block descriptor: {path}')
                    if codec == 0 and stored != logical:
                        raise ValueError(f'invalid DMROMFSN raw block size: {path}')
                    if nx_check_count:
                        nslices = (logical + NX_CHECK_SIZE - 1) // NX_CHECK_SIZE
                        if first_check > nx_check_count or nslices > nx_check_count - first_check:
                            raise ValueError(f'invalid DMROMFSN block check range: {path}')
                for bid in self.nx_refs:
                    if bid >= nx_block_count:
                        raise ValueError(f'invalid DMROMFSN block ref {bid}: {path}')
                self.nx_generation = nx_gen
                self.nx_data_end = nx_data_end
                self.nx_flags = nx_flags
                self.nx_verify_crc = bool((nx_flags & NX_FLAG_VERIFY_CRC) and nx_check_count > 0)
                self.nx_path = nx_path_str if _os.path.isabs(nx_path_str) else _os.path.abspath(_os.path.join(_os.path.dirname(self.path), nx_path_str))
            else:
                raise ValueError(f'invalid RomFS image header: {path}')
            if self.version != 4:
                if not 0 < count <= 0xffffffff or off < hdr_sz or off > self.stat.st_size or size != self.stat.st_size - off or count > size // ENT.size:
                    raise ValueError(f'invalid RomFS image header: {path}')
                if self.dict_size:
                    if self.dict_size > ZDICT_MAX or self.dict_off < hdr_sz or self.dict_off > off or self.dict_size > off - self.dict_off:
                        raise ValueError(f'invalid RomFS image dictionary range: {path}')
                elif self.dict_off:
                    raise ValueError(f'invalid RomFS image dictionary range: {path}')
            self.data_end = self.nx_data_end if self.version == 4 else off
            self._dict_bytes = None
            self._zstd_dict = None
            f.seek(off); self.index = f.read(size)
        if len(self.index) != size: raise ValueError(f'incomplete RomFS image: {path}')
        self.count, self.pool = count, count * ENT.size
        next_child = 1
        for k in range(count):
            a, b, no, nl, t, flags = self.entry(k)
            if no + nl > size - self.pool or t > 1 or (k == 0 and (t or nl)):
                raise ValueError(f'invalid RomFS image entry {k}: {path}')
            if not t:
                if flags: raise ValueError(f'invalid RomFS image entry {k}: {path}')
            elif self.version == 1:
                if flags > IMG_ENT_DAMAGED: raise ValueError(f'invalid RomFS image entry {k}: {path}')
            elif self.version == 4:
                if flags & ~(IMG_ENT_DAMAGED | IMG_ENT_PLAIN_HEAD): raise ValueError(f'invalid RomFS image entry {k}: {path}')
            else:
                comp = flags & IMG_ENT_COMP_MASK
                if (flags & ~(IMG_ENT_DAMAGED | IMG_ENT_COMP_MASK)) or (comp and (comp & (comp - 1))):
                    raise ValueError(f'invalid RomFS image entry {k}: {path}')
                if comp == IMG_ENT_ZSTD_DICT and not self.dict_size:
                    raise ValueError(f'invalid RomFS image entry {k}: {path}')
            name = self.name(k)
            if k and (not nl or nl > 0x300 or b'\0' in name or b'/' in name or b'\\' in name or name in (b'.', b'..')):
                raise ValueError(f'invalid RomFS image name: {path}')
            if t:
                if self.version == 4:
                    if (a >> 40) != 0: raise ValueError(f'invalid DMROMFSN entry range: {path}')
                    first_ref = a & 0xFFFFFFFF
                    log2 = (a >> 32) & 0xFF
                    if not 16 <= log2 <= 20: raise ValueError(f'invalid DMROMFSN chunk size log2: {path}')
                    nchunks = (((b - 1) >> log2) + 1) if b else 0
                    if first_ref > len(self.nx_refs) or nchunks > len(self.nx_refs) - first_ref:
                        raise ValueError(f'invalid DMROMFSN ref span: {path}')
                    chunk_sz = 1 << log2
                    for c in range(nchunks):
                        bid = self.nx_refs[first_ref + c]
                        assert self.nx_blocks is not None
                        expect_len = min(chunk_sz, b - c * chunk_sz)
                        if self.nx_blocks[int(bid)][2] != expect_len:  # pyright: ignore[reportCallIssue,reportArgumentType]
                            raise ValueError(f'DMROMFSN block logical size mismatch: {path}')
                else:
                    comp = flags & IMG_ENT_COMP_MASK
                    if not comp:
                        if a < hdr_sz or a > off or b > off - a: raise ValueError(f'invalid RomFS image file range: {path}')
                    elif comp in (IMG_ENT_ZSTD, IMG_ENT_ZSTD_DICT):
                        if not b or a < hdr_sz or a > off or off - a < 4: raise ValueError(f'invalid RomFS image file range: {path}')
                    else:
                        if not b or a < hdr_sz or a > off or off - a < 8: raise ValueError(f'invalid RomFS image file range: {path}')
            else:
                if a != next_child or a <= k or a > count or b > count - a: raise ValueError(f'invalid RomFS image tree: {path}')
                next_child += b
        if next_child != count: raise ValueError(f'unreachable RomFS image entries: {path}')
        for k in range(count):
            a, b, _, _, t, _ = self.entry(k)
            if not t and any(self.name(j - 1) >= self.name(j) for j in range(a + 1, a + b)):
                raise ValueError(f'unsorted or duplicate RomFS image names: {path}')

    def _nx_ensure_seal(self, fd):
        if self._nx_seal_loaded:
            return self._nx_seal
        hdrs = _pread_exact(fd, NX_DATA_START, 0, self.nx_path)
        pages = (hdrs[:NX_PAGE_SIZE], hdrs[NX_PAGE_SIZE:NX_DATA_START])
        valid = [False, False]
        gens = [0, 0]
        seals: list[tuple[bytes, bytes] | None] = [None, None]
        for s in range(2):
            page = pages[s]
            magic = page[:4]
            is_n18c = magic == NX18_MAGIC
            is_nxar = magic == NXAR_MAGIC
            if not is_n18c and not is_nxar:
                continue
            expected_crc = _crc32c(page[:252]) ^ (NX18_SEAL_CRC_XOR if is_n18c else 0)
            if expected_crc != struct.unpack_from('<I', page, 252)[0]:
                continue
            if any(page[256:]):
                continue
            if is_n18c:
                if page[228:236] != NX18_SEAL_TAG or not any(page[236:252]):
                    continue
                dk = hashlib.sha256(NX18_CART_SEAL_DOMAIN + page[236:252]).digest()
                seals[s] = (dk[:16], dk[16:24])
            elif any(page[228:252]):
                continue
            gens[s] = struct.unpack_from('<Q', page, 216)[0]
            valid[s] = True
        if not valid[0] and not valid[1]:
            raise ValueError(f'invalid NX header slots in {self.nx_path}')
        if valid[0] and valid[1] and gens[0] == gens[1] and pages[0][:256] != pages[1][:256]:
            raise ValueError(f'conflicting NX header slots in {self.nx_path}')
        active_slot = (1 if gens[1] > gens[0] else 0) if (valid[0] and valid[1]) else (0 if valid[0] else 1)
        if gens[active_slot] != self.nx_generation:
            raise ValueError(f'NX header generation mismatch in {self.nx_path}: got {gens[active_slot]}, want {self.nx_generation}')
        self._nx_seal = seals[active_slot]
        self._nx_seal_loaded = True
        return self._nx_seal

    def _nx_read_block(self, fd, bid):
        assert self.nx_blocks is not None
        seal = self._nx_ensure_seal(fd)
        data_off, stored, logical, codec, _, _, first_check = self.nx_blocks[bid]  # pyright: ignore[reportAssignmentType]
        raw = _pread_exact(fd, stored, data_off, self.nx_path)
        if seal is not None:
            raw = _nx18_ctr_crypt_offset(seal[0], seal[1], data_off, raw)
        if codec == 0:
            dec = raw
        elif codec == 1:
            z = _zstd()
            if z is None: raise RuntimeError('reading a zstd DMROMFSN image needs Python 3.14+ compression.zstd or backports.zstd')
            dec = z.decompress(raw)
            if len(dec) != logical:
                raise ValueError(f'DMROMFSN zstd size mismatch in {self.nx_path}: got {len(dec)}, want {logical}')
        else:
            raise ValueError(f'invalid DMROMFSN block codec {codec} in {self.path}')
        if self.nx_verify_crc:
            nslices = (logical + NX_CHECK_SIZE - 1) // NX_CHECK_SIZE
            for s in range(nslices):
                soff = s * NX_CHECK_SIZE
                if _crc32c(dec[soff:soff + NX_CHECK_SIZE]) != self.nx_checks[first_check + s]:
                    raise ValueError(f'DMROMFSN CRC-32C mismatch in {self.nx_path} block {bid} slice {s}')
        return dec

    def zstd_dict(self):
        if not self.dict_size: return None
        if self._zstd_dict is None:
            z = _zstd()
            if z is None: raise RuntimeError('reading a DMROMFS2 image needs Python 3.14+ compression.zstd or backports.zstd')
            with builtins.open(self.path, 'rb') as f:
                f.seek(self.dict_off); self._dict_bytes = f.read(self.dict_size)
            self._zstd_dict = z.ZstdDict(self._dict_bytes)
        return self._zstd_dict

    def decode_entry(self, fd, k):
        a, b, _, _, t, flags = self.entry(k)
        if not t: raise IsADirectoryError(self.path)
        if self.version == 4:
            if not b: return b''
            first_ref = a & 0xFFFFFFFF
            log2 = (a >> 32) & 0xFF
            nchunks = ((b - 1) >> log2) + 1
            out = bytearray()
            for c in range(nchunks):
                out += self._nx_read_block(fd, self.nx_refs[first_ref + c])
            return bytes(out)
        comp = flags & IMG_ENT_COMP_MASK
        if not comp:
            return _pread(fd, b, a) if b else b''
        z = _zstd()
        if z is None: raise RuntimeError('reading a DMROMFS2 image needs Python 3.14+ compression.zstd or backports.zstd')
        if comp in (IMG_ENT_ZSTD, IMG_ENT_ZSTD_DICT):
            slen, = struct.unpack('<I', _pread(fd, 4, a))
            if not slen or a + 4 + slen > self.data_end: raise ValueError(f'corrupt zstd entry in {self.path}')
            raw = _pread(fd, slen, a + 4)
            dd = self.zstd_dict() if comp == IMG_ENT_ZSTD_DICT else None
            out = z.decompress(raw, zstd_dict=dd) if dd is not None else z.decompress(raw)
            if len(out) != b: raise ValueError(f'zstd size mismatch in {self.path}: got {len(out)}, want {b}')
            return out
        if comp == IMG_ENT_ZSTD_BLK:
            bsz, nblk = struct.unpack('<II', _pread(fd, 8, a))
            if bsz < ZBLK_MIN or bsz > ZBLK_MAX or (bsz & (bsz - 1)) or nblk != (b + bsz - 1) // bsz:
                raise ValueError(f'corrupt block-zstd entry in {self.path}')
            tbl = struct.unpack(f'<{nblk}Q', _pread(fd, nblk * 8, a + 8))
            data_start = a + 8 + nblk * 8
            out = bytearray()
            prev = 0
            for bi, word in enumerate(tbl):
                is_raw = bool(word & IMG_ZBLK_RAW_BIT)
                end = word & ~IMG_ZBLK_RAW_BIT
                if end < prev or data_start + end > self.data_end: raise ValueError(f'corrupt block table in {self.path}')
                chunk = _pread(fd, end - prev, data_start + prev)
                expect = min(bsz, b - bi * bsz)
                dec = chunk if is_raw else z.decompress(chunk)
                if len(dec) != expect: raise ValueError(f'block-zstd size mismatch in {self.path}')
                out += dec; prev = end
            return bytes(out)
        raise ValueError(f'unknown compression flags {flags:#x} in {self.path}')

    def entry(self, k): return ENT.unpack_from(self.index, k * ENT.size)
    def name(self, k):
        _, _, no, nl, _, _ = self.entry(k)
        return self.index[self.pool + no:self.pool + no + nl]

    def find(self, relative):
        k = 0
        for part in relative.split('/'):
            if not part or part == '.': continue
            a, b, _, _, t, _ = self.entry(k)
            if t: raise NotADirectoryError(relative)
            lo, hi, wanted = a, a + b, _os.fsencode(part)
            while lo < hi:
                mid = (lo + hi) // 2
                if self.name(mid) < wanted: lo = mid + 1
                else: hi = mid
            if lo == a + b or self.name(lo) != wanted: raise FileNotFoundError(relative)
            k = lo
        return k

    def children(self, k):
        a, b, _, _, t, _ = self.entry(k)
        if t: raise NotADirectoryError(self.path)
        return ((_os.fsdecode(self.name(j)), j) for j in range(a, a + b))


@functools.lru_cache(maxsize=8)
def _image(path, identity): return Image(path) if is_image(path) else None


def is_image(path):
    try:
        with builtins.open(path, 'rb') as f: return f.read(8) in (MAGIC, MAGIC2, MAGIC4)
    except (OSError, TypeError): return False


def _identity(st: _os.stat_result): return st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


_scan_descriptors: ContextVar[dict[str, tuple[tuple[int, int, int, int], int]] | None] = ContextVar('_scan_descriptors', default=None)


@contextmanager
def reuse_descriptors(roots):
    """Keep one backing descriptor per RomFS image for a scan. Each reader still owns a duplicate for pread and bounded mmap."""
    with ExitStack() as stack:
        descriptors = {}
        for path in dict.fromkeys(map(_os.path.abspath, roots)):
            if not is_image(path): continue
            fd = stack.enter_context(builtins.open(path, 'rb')).fileno()
            descriptors[path] = (_identity(_os.fstat(fd)), fd)
        token = _scan_descriptors.set(descriptors)
        try:
            yield
        finally:
            _scan_descriptors.reset(token)


def _resolve(path):
    p = _os.path.abspath(_os.fsdecode(path))
    sep = _os.sep
    parts = p.split(sep)
    for i, part in enumerate(parts):
        if not part.endswith('.img'): continue
        image = sep.join(parts[:i + 1])
        try: st = _os.stat(image)
        except OSError: continue
        if not _stat.S_ISREG(st.st_mode): continue
        loaded = _image(image, _identity(st))
        if loaded is not None: return loaded, '/'.join(parts[i + 1:])
    return None


def source(extraction):
    image = _Path(extraction) / 'RomFS.img'
    return Path(image if image.is_file() else _Path(extraction) / 'RomFS')


_fd_ranges = {}


def _pread(fd, n, offset):
    if hasattr(_os, 'pread'): return _os.pread(fd, n, offset)
    _os.lseek(fd, offset, _os.SEEK_SET)
    return _os.read(fd, n)


def _pread_exact(fd, n, offset, path):
    buf = bytearray()
    got = 0
    while got < n:
        chunk = _pread(fd, n - got, offset + got)
        if not chunk:
            raise OSError(errno.EIO, f'truncated backing file {path}')
        buf += chunk
        got += len(chunk)
    return bytes(buf)


class _File(io.RawIOBase):
    def __init__(self, image, k):
        open_flags = _os.O_RDONLY | getattr(_os, 'O_BINARY', 0)
        if image.version == 4:
            self.fd = _os.open(image.nx_path, open_flags)
        else:
            descriptors = _scan_descriptors.get()
            backing = descriptors.get(image.path) if descriptors is not None else None
            self.fd = _os.dup(backing[1]) if backing is not None and backing[0] == _identity(image.stat) else _os.open(image.path, open_flags)
        self.image, self.k = image, k
        self.start, self.length, _, _, _, self.flags = image.entry(k)
        self.comp = 0 if image.version == 4 else (self.flags & IMG_ENT_COMP_MASK)
        self._buf = None
        self._blk_hdr = None
        self._blk_cache = (-1, b'')
        self.pos = 0
        _fd_ranges[self.fd] = (self.start, self.length, self.comp, image, k)
    def readable(self): return True
    def seekable(self): return True
    def fileno(self): return self.fd
    def tell(self): return self.pos
    def seek(self, offset, whence=0):
        pos = offset + (self.pos if whence == 1 else self.length if whence == 2 else 0)
        if whence not in (0, 1, 2) or pos < 0: raise ValueError('invalid seek')
        self.pos = pos; return pos
    def _read_comp(self, n):
        if self.comp == IMG_ENT_ZSTD_BLK:
            if self._blk_hdr is None:
                bsz, nblk = struct.unpack('<II', _pread(self.fd, 8, self.start))
                if bsz < ZBLK_MIN or bsz > ZBLK_MAX or (bsz & (bsz - 1)) or nblk != (self.length + bsz - 1) // bsz:
                    raise ValueError(f'corrupt block-zstd entry in {self.image.path}')
                tbl = struct.unpack(f'<{nblk}Q', _pread(self.fd, nblk * 8, self.start + 8))
                self._blk_hdr = (bsz, nblk, tbl, self.start + 8 + nblk * 8)
            bsz, nblk, tbl, data_start = self._blk_hdr
            z = _zstd()
            if z is None: raise RuntimeError('reading a DMROMFS2 image needs Python 3.14+ compression.zstd or backports.zstd')
            out = bytearray()
            rem, cur = n, self.pos
            while rem > 0:
                bi, in_blk = divmod(cur, bsz)
                blk_len = min(bsz, self.length - bi * bsz)
                take = min(rem, blk_len - in_blk)
                if self._blk_cache[0] == bi:
                    block = self._blk_cache[1]
                else:
                    prev = 0 if bi == 0 else (tbl[bi - 1] & ~IMG_ZBLK_RAW_BIT)
                    word = tbl[bi]; is_raw = bool(word & IMG_ZBLK_RAW_BIT); end = word & ~IMG_ZBLK_RAW_BIT
                    if end < prev or data_start + end > self.image.data_end: raise ValueError(f'corrupt block table in {self.image.path}')
                    raw = _pread(self.fd, end - prev, data_start + prev)
                    block = raw if is_raw else z.decompress(raw)
                    if len(block) != blk_len: raise ValueError(f'block-zstd size mismatch in {self.image.path}')
                    self._blk_cache = (bi, block)
                out += block[in_blk:in_blk + take]
                cur += take; rem -= take
            return bytes(out)
        if self._buf is None: self._buf = self.image.decode_entry(self.fd, self.k)
        return self._buf[self.pos:self.pos + n]
    def _read_nx(self, n):
        first_ref = self.start & 0xFFFFFFFF
        log2 = (self.start >> 32) & 0xFF
        chunk_sz = 1 << log2
        out = bytearray()
        rem, cur = n, self.pos
        while rem > 0:
            ci = cur >> log2
            in_blk = cur & (chunk_sz - 1)
            bid = self.image.nx_refs[first_ref + ci]
            if self._blk_cache[0] == bid:
                block = self._blk_cache[1]
            else:
                block = self.image._nx_read_block(self.fd, bid)
                self._blk_cache = (bid, block)
            take = min(rem, len(block) - in_blk)
            out += block[in_blk:in_blk + take]
            cur += take; rem -= take
        return bytes(out)
    def read(self, size=-1):
        self._checkClosed()
        rem = max(0, self.length - self.pos)
        n = rem if size is None or size < 0 else min(size, rem)
        if not n: return b''
        if self.image.version == 4:
            data = self._read_nx(n)
        else:
            data = self._read_comp(n) if self.comp else _pread(self.fd, n, self.start + self.pos)
        self.pos += len(data)
        return data
    def readinto(self, buffer):
        self._checkClosed()
        size = min(len(buffer), max(0, self.length - self.pos))
        if not size: return 0
        if self.image.version == 4:
            data = self._read_nx(size)
        else:
            data = self._read_comp(size) if self.comp else _pread(self.fd, size, self.start + self.pos)
        buffer[:len(data)] = data; self.pos += len(data)
        return len(data)
    def close(self):
        if not self.closed:
            _fd_ranges.pop(self.fd, None); _os.close(self.fd)
        super().close()


# Type checkers see the builtin's overloads, so a reader's open(..., 'rb').read() stays bytes and 'r' stays str.
if TYPE_CHECKING:
    from builtins import open
else:
    def open(file, mode='r', buffering=-1, encoding=None, errors=None, newline=None, **kwargs):
        resolved = _resolve(file) if not isinstance(file, int) else None
        if not resolved: return builtins.open(file, mode, buffering, encoding, errors, newline, **kwargs)
        if mode not in ('r', 'rb', 'rt'): raise OSError(errno.EROFS, 'RomFS images are read-only', file)
        image, relative = resolved; k = image.find(relative)
        if not image.entry(k)[4]: raise IsADirectoryError(file)
        raw = _File(image, k)
        if buffering == 0 and 'b' in mode: return raw
        reader = io.BufferedReader(raw, io.DEFAULT_BUFFER_SIZE if buffering < 0 else buffering or io.DEFAULT_BUFFER_SIZE)
        return reader if 'b' in mode else io.TextIOWrapper(reader, encoding=encoding, errors=errors, newline=newline)


def stat(path, **kwargs):
    resolved = _resolve(path)
    if not resolved: return _os.stat(path, **kwargs)
    image, relative = resolved
    return _stat_of(image, image.find(relative))


def _stat_of(image, k):
    a, b, _, _, t, _ = image.entry(k); s = image.stat
    return SimpleNamespace(st_mode=(_stat.S_IFREG | 0o444) if t else (_stat.S_IFDIR | 0o555), st_size=b if t else 0,
                           st_ino=k + 1, st_dev=s.st_dev, st_mtime=s.st_mtime, st_mtime_ns=s.st_mtime_ns,
                           st_ctime=s.st_ctime, st_ctime_ns=s.st_ctime_ns, st_atime=s.st_atime, st_atime_ns=s.st_atime_ns)


def exists(path):
    try: stat(path); return True
    except OSError: return False
def isdir(path):
    try: return _stat.S_ISDIR(stat(path).st_mode)
    except OSError: return False
def isfile(path):
    try: return _stat.S_ISREG(stat(path).st_mode)
    except OSError: return False


class _Entry:   # an image entry a listing found: its image and index answer stat / is_dir / is_file, with no path resolved again (a walk of Ocarina of Time's 186,583 files
    # resolved each one from the root: os.stat of the image and a search per path part, 20 s of every build's shader sources check)
    def __init__(self, parent, name, image, k): self.name, self.path, self._image, self._k = name, _os.path.join(parent, name), image, k
    def stat(self, **kwargs): return _stat_of(self._image, self._k)
    def is_dir(self, **kwargs): return not self._image.entry(self._k)[4]
    def is_file(self, **kwargs): return bool(self._image.entry(self._k)[4])
    def is_symlink(self): return False
    def inode(self): return self._k + 1
    def __fspath__(self): return self.path


class _Scan:
    def __init__(self, entries): self.entries = iter(entries)
    def __iter__(self): return self
    def __next__(self): return next(self.entries)
    def __enter__(self): return self
    def __exit__(self, *args): self.close()
    def close(self): pass


def scandir(path):
    resolved = _resolve(path)
    if not resolved: return _os.scandir(path)
    image, relative = resolved
    return _Scan(_Entry(path, name, image, k) for name, k in image.children(image.find(relative)))


def walk(top, topdown=True, onerror=None, followlinks=False):
    if not _resolve(top):
        yield from _os.walk(top, topdown=topdown, onerror=onerror, followlinks=followlinks); return
    stack: list[tuple[str, bool, list[str], list[str]]] = [(str(top), False, [], [])]
    while stack:
        path, visited, dirs, files = stack.pop()
        if visited:
            yield str(path), dirs, files
            continue
        try:
            dirs, files = [], []
            with scandir(path) as entries:
                for e in entries: (dirs if e.is_dir() else files).append(e.name)
        except OSError as error:
            if onerror: onerror(error)
            continue
        if topdown: yield str(path), dirs, files
        else: stack.append((path, True, dirs, files))
        for name in reversed(dirs): stack.append((_os.path.join(path, name), False, [], []))


class Path(type(_Path())):
    def stat(self, **kwargs): return stat(self, **kwargs)
    def exists(self, **kwargs): return exists(self)
    def is_dir(self, **kwargs): return isdir(self)
    def is_file(self, **kwargs): return isfile(self)
    def read_bytes(self):
        with self.open('rb') as f: return f.read()
    def read_text(self, encoding=None, errors=None, newline=None):
        with self.open('r', encoding=encoding, errors=errors, newline=newline) as f: return f.read()
    def open(self, mode='r', buffering=-1, encoding=None, errors=None, newline=None):
        return open(self, mode, buffering, encoding, errors, newline)
    def iterdir(self):
        with scandir(self) as entries:
            for e in entries: yield self / e.name
    def glob(self, pattern, **kwargs):
        if not _resolve(self): yield from super().glob(pattern, **kwargs); return
        if '/' not in pattern:
            yield from (p for p in self.iterdir() if fnmatch.fnmatchcase(p.name, pattern)); return
        tail = pattern[3:] if pattern.startswith('**/') and '/' not in pattern[3:] else None
        for directory, dirs, files in walk(self):
            if tail is not None:
                for name in dirs + files:
                    if fnmatch.fnmatchcase(name, tail): yield Path(directory) / name
                continue
            for name in dirs + files:
                p = Path(directory) / name; rel = p.relative_to(self).as_posix()
                if fnmatch.fnmatchcase(rel, pattern) or (pattern.startswith('**/') and fnmatch.fnmatchcase(rel, pattern[3:])): yield p
    def rglob(self, pattern, **kwargs):
        if not _resolve(self): yield from super().rglob(pattern, **kwargs); return
        yield from self.glob('**/' + str(pattern))


class _PathOps:
    exists = staticmethod(exists); isdir = staticmethod(isdir); isfile = staticmethod(isfile)
    getsize = staticmethod(lambda path: stat(path).st_size)
    def __getattr__(self, name): return getattr(_os.path, name)
class _OS:
    path = _PathOps()
    stat = staticmethod(stat); scandir = staticmethod(scandir); walk = staticmethod(walk)
    @staticmethod
    def listdir(path):
        with scandir(path) as entries: return [e.name for e in entries]
    def __getattr__(self, name): return getattr(_os, name)
os = _OS()


class _Map:
    """mmap-compatible bounded buffer. Python 3.12's buffer protocol keeps archive parsing zero-copy."""
    def __init__(self, fd, start, length):
        self.length, self.pos = length, 0
        if length == 0:
            self.delta = 0; self.mapping = None; self.view = memoryview(b'')
        else:
            self.delta = start % _mmap.ALLOCATIONGRANULARITY
            self.mapping = _mmap.mmap(fd, length + self.delta, access=_mmap.ACCESS_READ, offset=start - self.delta)
            self.view = memoryview(self.mapping)[self.delta:self.delta + length]
    def __buffer__(self, flags): return self.view
    def __len__(self): return self.length
    def __getitem__(self, key):
        value = self.view[key]
        return value.tobytes() if isinstance(key, slice) else value
    def __contains__(self, value): return self.find(value) >= 0
    def find(self, value, start=0, end=None):
        a, b, _ = slice(start, end).indices(self.length)
        if self.mapping is None: return 0 if value == b'' and a <= b else -1
        found = self.mapping.find(value, self.delta + a, self.delta + b)
        return found - self.delta if found >= 0 else -1
    def rfind(self, value, start=0, end=None):
        a, b, _ = slice(start, end).indices(self.length)
        if self.mapping is None: return 0 if value == b'' and a <= b else -1
        found = self.mapping.rfind(value, self.delta + a, self.delta + b)
        return found - self.delta if found >= 0 else -1
    def index(self, value, start=0, end=None):
        found = self.find(value, start, end)
        if found < 0: raise ValueError('subsection not found')
        return found
    def size(self): return self.length
    def tell(self): return self.pos
    def seek(self, offset, whence=0):
        pos = offset + (self.pos if whence == 1 else self.length if whence == 2 else 0)
        if whence not in (0, 1, 2) or not 0 <= pos <= self.length: raise ValueError('invalid mmap seek')
        self.pos = pos
    def read(self, size=-1):
        end = self.length if size < 0 else min(self.length, self.pos + size)
        data = self[self.pos:end]; self.pos = end; return data
    def close(self):
        self.view.release()
        if self.mapping is not None: self.mapping.close()
    def __enter__(self): return self
    def __exit__(self, *args): self.close()


class _BytesMap:
    """Read-only mmap-compatible buffer over decompressed DMROMFS2 entry bytes."""
    def __init__(self, data):
        self._data = data; self.length = len(data); self.pos = 0; self.view = memoryview(data)
    def __buffer__(self, flags): return self.view
    def __len__(self): return self.length
    def __getitem__(self, key):
        value = self.view[key]
        return value.tobytes() if isinstance(key, slice) else value
    def __contains__(self, value): return self._data.find(value) >= 0
    def find(self, value, start=0, end=None): return self._data.find(value, start, end)
    def rfind(self, value, start=0, end=None): return self._data.rfind(value, start, end)
    def index(self, value, start=0, end=None): return self._data.index(value, start, end)
    def size(self): return self.length
    def tell(self): return self.pos
    def seek(self, offset, whence=0):
        pos = offset + (self.pos if whence == 1 else self.length if whence == 2 else 0)
        if whence not in (0, 1, 2) or not 0 <= pos <= self.length: raise ValueError('invalid mmap seek')
        self.pos = pos
    def read(self, size=-1):
        end = self.length if size < 0 else min(self.length, self.pos + size)
        data = self[self.pos:end]; self.pos = end; return data
    def close(self): self.view.release()
    def __enter__(self): return self
    def __exit__(self, *args): self.close()


class _FileMap(_mmap.mmap):
    """A plain file's mapping. mmap has no membership test of its own, so `magic in mapping` compared the magic with one byte at a time and was always false; _Map answers as bytes do.
    From 0: mmap.find starts at the read position"""
    def __contains__(self, value): return self.find(value, 0) >= 0


class _Mmap:
    @staticmethod
    def mmap(fd, length, *args, **kwargs):
        if fd not in _fd_ranges: return _FileMap(fd, length, *args, **kwargs)
        if sys.version_info < (3, 12): raise RuntimeError('RomFS image archive scans require Python 3.12 or newer')
        if args or kwargs.get('access', _mmap.ACCESS_READ) != _mmap.ACCESS_READ: raise ValueError('RomFS mappings are read-only')
        start, size, comp, image, k = _fd_ranges[fd]; offset = kwargs.get('offset', 0)
        if offset < 0 or offset > size or (length and length > size - offset): raise ValueError('mapping exceeds RomFS file')
        if comp or image.version == 4:
            full = image.decode_entry(fd, k)
            end = offset + (length or size - offset)
            return _BytesMap(full[offset:end])
        return _Map(fd, start + offset, length or size - offset)
    def __getattr__(self, name): return getattr(_mmap, name)
mmap = _Mmap()


if __name__ == '__main__':
    try:
        root = Path(sys.argv[1]); marker = sys.argv[2] if len(sys.argv) > 2 else ''
        if not root.is_dir() or not (root / marker).exists(): raise FileNotFoundError(f'missing RomFS marker {marker!r} in {root}')
    except (OSError, ValueError, IndexError, struct.error) as error: sys.exit(f'[RED] {error}')
